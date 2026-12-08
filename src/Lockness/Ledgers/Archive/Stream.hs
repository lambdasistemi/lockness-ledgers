{- |
Module      : Lockness.Ledgers.Archive.Stream
Description : The change stream and the per-block statistics files
License     : Apache-2.0

Two append-only text files beside the database.

The change stream holds, for every block inside the trailing window,
a header line and one line per output created and per output
consumed:

@
B  slot  block-hash
C  tx-id#index  size  address
S  tx-id#index
@

The statistics file holds one line per applied block:

@
slot  block-hash  transactions  outputs-created  bytes-created  outputs-spent
@

Both are written before the block is committed to the database and
cut back to the database's last block when the scan starts or rolls
back, so a block the database never took leaves no line behind.
-}
module Lockness.Ledgers.Archive.Stream
    ( Streams
    , openStreams
    , closeStreams
    , appendBlock
    , cutAfter
    , cutStreams
    , clearStreams
    , liveOutputList
    , changeStreamPath
    , statsPath
    ) where

import Control.Monad (forM_, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base16 qualified as Base16
import Data.ByteString.Builder (Builder)
import Data.ByteString.Builder qualified as Builder
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Lazy.Char8 qualified as BLC
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.Word (Word64)
import Lockness.Ledgers.Archive.Types
    ( BlockFacts (..)
    , BlockPoint (..)
    , OutputFact (..)
    , OutputRef (..)
    , TxId (..)
    , consumedInputs
    , createdOutputs
    )
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.IO
    ( BufferMode (..)
    , Handle
    , IOMode (..)
    , SeekMode (..)
    , hClose
    , hFlush
    , hSeek
    , hSetBuffering
    , hSetFileSize
    , openBinaryFile
    , withBinaryFile
    )
import System.IO qualified as IO

-- | The two files of a scan, open for appending.
data Streams = Streams
    { stDirectory :: FilePath
    , stWindowStart :: Word64
    , stHandles :: IORef (Handle, Handle)
    -- ^ The change stream and the statistics file.
    }

-- | The change stream of a directory.
changeStreamPath :: FilePath -> FilePath
changeStreamPath dir = dir </> "change-stream.tsv"

-- | The statistics file of a directory.
statsPath :: FilePath -> FilePath
statsPath dir = dir </> "block-stats.tsv"

{- | Open both files of a directory for appending. Blocks of slot
@windowStart@ and later enter the change stream.
-}
openStreams :: FilePath -> Word64 -> IO Streams
openStreams dir windowStart = do
    handles <- openBoth dir >>= newIORef
    pure (Streams dir windowStart handles)

openBoth :: FilePath -> IO (Handle, Handle)
openBoth dir =
    (,)
        <$> openAppend (changeStreamPath dir)
        <*> openAppend (statsPath dir)
  where
    openAppend path = do
        h <- openBinaryFile path AppendMode
        hSetBuffering h (BlockBuffering Nothing)
        pure h

-- | Close both files.
closeStreams :: Streams -> IO ()
closeStreams streams = do
    (change, stats) <- readIORef (stHandles streams)
    hClose change
    hClose stats

-- | Append what one block says to both files.
appendBlock :: Streams -> BlockFacts -> IO ()
appendBlock streams facts = do
    (change, stats) <- readIORef (stHandles streams)
    BL.hPut stats (Builder.toLazyByteString statsLine)
    hFlush stats
    when (slot >= stWindowStart streams) $ do
        BL.hPut change (Builder.toLazyByteString changeLines)
        hFlush change
  where
    BlockPoint slot hash = bfPoint facts
    txs = bfTxs facts
    created = concatMap createdOutputs txs
    spent = concatMap consumedInputs txs
    statsLine =
        Builder.word64Dec slot
            <> tab
            <> hex hash
            <> tab
            <> Builder.intDec (length txs)
            <> tab
            <> Builder.intDec (length created)
            <> tab
            <> Builder.word64Dec (sum (fromIntegral . ofSize <$> created))
            <> tab
            <> Builder.intDec (length spent)
            <> newline
    changeLines =
        Builder.char7 'B'
            <> tab
            <> Builder.word64Dec slot
            <> tab
            <> hex hash
            <> newline
            <> foldMap createdLine created
            <> foldMap spentLine spent
    createdLine out =
        Builder.char7 'C'
            <> tab
            <> refText (ofRef out)
            <> tab
            <> Builder.word32Dec (ofSize out)
            <> tab
            <> hex (ofAddress out)
            <> newline
    spentLine ref =
        Builder.char7 'S' <> tab <> refText ref <> newline

refText :: OutputRef -> Builder
refText (OutputRef (TxId tx) ix) =
    hex tx <> Builder.char7 '#' <> Builder.word32Dec ix

hex :: ByteString -> Builder
hex = Builder.byteString . Base16.encode

tab, newline :: Builder
tab = Builder.char7 '\t'
newline = Builder.char7 '\n'

{- | Cut the open files of a scan back to a slot. The files are closed
for the cut and opened again for appending, because a file open for
writing cannot also be opened for the cut.
-}
cutStreams :: Streams -> Word64 -> IO ()
cutStreams streams slot = do
    closeStreams streams
    cutAfter (stDirectory streams) slot
    openBoth (stDirectory streams) >>= writeIORef (stHandles streams)

{- | Remove the records of every block after a slot, from both files
of a directory. Files that do not exist are left alone.
-}
cutAfter :: FilePath -> Word64 -> IO ()
cutAfter dir slot = do
    cutFile (changeStreamPath dir) changeHeader
    cutFile (statsPath dir) statsHeader
  where
    cutFile path header = do
        exists <- doesFileExist path
        when exists (cutFileAfter path header slot)
    changeHeader line = case BC.split '\t' line of
        ["B", s, _] -> readSlot s
        _ -> Nothing
    statsHeader line = case BC.split '\t' line of
        (s : _ : _) -> readSlot s
        _ -> Nothing
    readSlot s = case BC.readInteger s of
        Just (n, rest) | BS.null rest -> Just (fromInteger n)
        _ -> Nothing

{- | Cut a file back to the start of its first block header whose slot
is above the given one. The file is read from its end in growing
windows until a header at or below the slot, or the start, is seen.
-}
cutFileAfter
    :: FilePath -> (ByteString -> Maybe Word64) -> Word64 -> IO ()
cutFileAfter path headerSlot slot =
    withBinaryFile path ReadWriteMode $ \h -> do
        size <- IO.hFileSize h
        offset <- findCut h size (1024 * 1024)
        when (offset < size) $ hSetFileSize h offset
  where
    findCut h size window = do
        let start = max 0 (size - window)
        hSeek h AbsoluteSeek start
        chunk <- BS.hGet h (fromIntegral (size - start))
        let lines' = offsetLines start chunk
            -- a window that starts inside a line cannot vouch for its first line
            usable
                | start == 0 = lines'
                | otherwise = drop 1 lines'
            headers =
                [ (o, s)
                | (o, line) <- usable
                , Just s <- [headerSlot line]
                ]
            above = takeWhileEnd ((> slot) . snd) headers
        case () of
            _
                | length above < length headers || start == 0 ->
                    pure (case above of (o, _) : _ -> o; [] -> size)
                | otherwise -> findCut h size (window * 4)
    takeWhileEnd p = reverse . takeWhile p . reverse

offsetLines :: Integer -> ByteString -> [(Integer, ByteString)]
offsetLines start chunk = go start (BC.split '\n' chunk)
  where
    go _ [] = []
    go o [l]
        | BS.null l = []
        | otherwise = [(o, l)]
    go o (l : ls) =
        (o, l) : go (o + fromIntegral (BS.length l) + 1) ls

{- | The outputs of a change stream still unspent at its end, one per
line as @tx-id#index address@, in the order they were created.
Returns how many it wrote.
-}
liveOutputList :: FilePath -> FilePath -> IO Int
liveOutputList streamPath outPath = do
    contents <- BLC.readFile streamPath
    let records = [BL.toStrict l | l <- BLC.lines contents]
        spent =
            Map.fromList
                [ (ref, ())
                | ["S", ref] <- BC.split '\t' <$> records
                ]
        live =
            [ ref <> " " <> address
            | ["C", ref, _, address] <- BC.split '\t' <$> records
            , Map.notMember ref spent
            ]
    withBinaryFile outPath WriteMode $ \h ->
        forM_ live $ \line -> BS.hPut h line >> BS.hPut h "\n"
    pure (length live)

-- | Empty both files of a directory, when they exist.
clearStreams :: FilePath -> IO ()
clearStreams dir =
    forM_ [changeStreamPath dir, statsPath dir] $ \path -> do
        exists <- doesFileExist path
        when exists $ withBinaryFile path ReadWriteMode (`hSetFileSize` 0)
