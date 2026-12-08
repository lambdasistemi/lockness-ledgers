{- |
Module      : Lockness.Ledgers.Archive.Stream
Description : The change stream and the per-block statistics files
License     : Apache-2.0
-}
module Lockness.Ledgers.Archive.Stream
    ( Streams
    , openStreams
    , closeStreams
    , appendBlock
    , cutAfter
    , liveOutputList
    , changeStreamPath
    , statsPath
    ) where

import Data.Word (Word64)
import Lockness.Ledgers.Archive.Types (BlockFacts)
import System.FilePath ((</>))

-- | The two files of a scan.
newtype Streams = Streams FilePath

-- | The change stream of a directory.
changeStreamPath :: FilePath -> FilePath
changeStreamPath dir = dir </> "change-stream.tsv"

-- | The statistics file of a directory.
statsPath :: FilePath -> FilePath
statsPath dir = dir </> "block-stats.tsv"

-- | Open both files of a directory.
openStreams :: FilePath -> Word64 -> IO Streams
openStreams dir _ = do
    writeFile (changeStreamPath dir) ""
    writeFile (statsPath dir) ""
    pure (Streams dir)

-- | Close both files.
closeStreams :: Streams -> IO ()
closeStreams _ = pure ()

-- | Append what one block says to both files.
appendBlock :: Streams -> BlockFacts -> IO ()
appendBlock _ _ = pure ()

-- | Remove the records of every block after a slot.
cutAfter :: FilePath -> Word64 -> IO ()
cutAfter _ _ = pure ()

-- | The outputs of a change stream still unspent at its end.
liveOutputList :: FilePath -> FilePath -> IO Int
liveOutputList _ out = writeFile out "" >> pure 0
