{- |
Module      : Lockness.Services.Archive.Stream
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

Both are written before the block is committed to the database. The
commit records the length of each file after the block, and a start or a
rollback cuts each file to exactly that length, so a block the database
never took, or a torn write of one, leaves nothing behind.
-}
module Lockness.Services.Archive.Stream
    ( Streams
    , openStreams
    , closeStreams
    , appendBlock
    , truncateFiles
    , truncateStreams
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
import Lockness.Services.Archive.Types
    ( BlockFacts (..)
    , BlockPoint (..)
    , OutputFact (..)
    , OutputRef (..)
    , SideLengths (..)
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
    , hClose
    , hFlush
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
appendBlock :: Streams -> BlockFacts -> IO SideLengths
appendBlock streams facts = do
    (change, stats) <- readIORef (stHandles streams)
    BL.hPut stats (Builder.toLazyByteString statsLine)
    hFlush stats
    when (slot >= stWindowStart streams) $ do
        BL.hPut change (Builder.toLazyByteString changeLines)
        hFlush change
    SideLengths <$> size change <*> size stats
  where
    BlockPoint slot hash = bfPoint facts
    txs = bfTxs facts
    created = concatMap createdOutputs txs
    spent = concatMap consumedInputs txs
    size h = fromIntegral <$> IO.hFileSize h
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

{- | Cut both files of a directory to exactly the lengths recorded when a
block was committed. Nothing is parsed: whatever follows those lengths, a
torn record included, is not part of the committed state. A file shorter
than its recorded length is refused.
-}
truncateFiles :: FilePath -> SideLengths -> IO ()
truncateFiles dir (SideLengths change stats) = do
    cut (changeStreamPath dir) change
    cut (statsPath dir) stats
  where
    cut path wanted = do
        exists <- doesFileExist path
        if exists
            then withBinaryFile path ReadWriteMode $ \h -> do
                size <- IO.hFileSize h
                when (size < fromIntegral wanted) $
                    ioError $
                        userError $
                            path
                                <> " holds "
                                <> show size
                                <> " bytes, fewer than the "
                                <> show wanted
                                <> " the database committed"
                hSetFileSize h (fromIntegral wanted)
            else
                when (wanted > 0) $
                    ioError (userError (path <> " is missing"))

{- | Cut the open files of a scan to recorded lengths and go on
appending: the files are closed for the cut and opened again.
-}
truncateStreams :: Streams -> SideLengths -> IO ()
truncateStreams streams sides = do
    closeStreams streams
    truncateFiles (stDirectory streams) sides
    openBoth (stDirectory streams) >>= writeIORef (stHandles streams)
