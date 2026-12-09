{- |
Module      : Test.Archive
Description : An archive database on disk for a test, and fixtures applied to it
License     : Apache-2.0
-}
module Test.Archive
    ( withTempArchive
    , recorded
    , Recorded (..)
    , factsOf
    , applyBlocks
    , withTempDirectory
    , fixtureBlocks
    , fakeNode
    , applyWithSides
    , sameLines
    , entries
    , dumpColumns
    , expectedOf
    ) where

import Cardano.Node.Client.Types (Block)
import Control.Exception (bracket)
import Control.Monad (forM_)
import Data.ByteString.Base16 qualified as Base16
import Data.ByteString.Char8 qualified as BC
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Word (Word64)
import Database.KV.Cursor (Entry (..), firstEntry, nextEntry)
import Database.KV.Transaction (GCompare, KV, Transaction, iterating)
import Lockness.Services.Archive.Columns (ArchiveTx, Cols (..))
import Lockness.Services.Archive.Extract (extractBlockFacts)
import Lockness.Services.Archive.Node
    ( NodeConnection (..)
    , NodeRefusal (..)
    )
import Lockness.Services.Archive.Scan
    ( ArchiveHandle (..)
    , withArchiveHandle
    )
import Lockness.Services.Archive.Types
import System.Directory
    ( createDirectory
    , getTemporaryDirectory
    , removeDirectoryRecursive
    , removeFile
    )
import System.Environment (lookupEnv)
import System.FilePath ((</>))
import System.IO (hClose, openTempFile)
import Test.Fixtures
import Test.Hspec (Expectation, expectationFailure)
import Test.Independent

-- | A fixture's point and the point of the block before it, as fetched.
data Recorded = Recorded
    { rcPoint :: BlockPoint
    , rcPredecessor :: Predecessor
    }

-- | Read the record of the fetched blocks.
recorded :: IO (Map String Recorded)
recorded = do
    fromEnvironment <- lookupEnv "ARCHIVE_FIXTURES"
    let dir = fromMaybe "test/fixtures" fromEnvironment
    contents <- readFile (dir </> "blocks.tsv")
    pure . Map.fromList $
        [ (name, Recorded (BlockPoint (read slot) (unhex hash)) predecessor)
        | line <- drop 1 (lines contents)
        , (name : _ : afterSlot : afterHash : slot : hash : _) <-
            [splitTabs line]
        , let predecessor
                | afterSlot == "origin" = AtOrigin
                | otherwise = After (BlockPoint (read afterSlot) (unhex afterHash))
        ]
  where
    unhex = either error id . Base16.decode . BC.pack
    splitTabs s = case break (== '\t') s of
        (a, []) -> [a]
        (a, _ : rest) -> a : splitTabs rest

-- | The facts of a fixture, with the point it was fetched at.
factsOf :: Fixture -> BlockFacts
factsOf = extractBlockFacts . fxBlock

-- | What the fixture's bytes say, independently of the extraction.
expectedOf :: Fixture -> Expected
expectedOf = expectedFromWire . fxWire

-- | A fresh archive in a temporary directory, removed afterwards.
withTempArchive
    :: ArchiveFilters
    -> (ArchiveHandle -> FilePath -> IO a)
    -> IO a
withTempArchive filters action =
    withTempDirectory $ \dir ->
        withArchiveHandle (dir </> "db") filters 2160 $ \handle ->
            action handle dir

{- | Apply fixtures in order as the scanner does: each block with the
point it was fetched after.
-}
applyBlocks :: ArchiveHandle -> Bool -> [Fixture] -> IO ()
applyBlocks handle within fixtures = do
    records <- recorded
    forM_ fixtures $ \fx ->
        case Map.lookup (fxName fx) records of
            Nothing -> fail ("no record of " <> fxName fx)
            Just r ->
                ahApply handle within (factsOf fx) (rcPredecessor r) (SideLengths 0 0)

-- | Every entry of a column, in key order.
entries
    :: (GCompare t)
    => t (KV k v)
    -> Transaction IO cf t op [(k, v)]
entries column = iterating column (firstEntry >>= go)
  where
    go Nothing = pure []
    go (Just Entry{entryKey = k, entryValue = v}) =
        ((k, v) :) <$> (nextEntry >>= go)

-- | Every column but the rollback log, as text, to compare two states.
dumpColumns :: ArchiveHandle -> IO [[String]]
dumpColumns handle =
    ahRead handle $ do
        a <- shown TxIndexCol
        b <- shown BlocksCol
        c <- shown SpentByCol
        d <- shown AssetTxsCol
        e <- shown FilteredCol
        f <- shown LiveCol
        pure [a, b, c, d, e, f]
  where
    shown :: (Show k, Show v) => Cols (KV k v) -> ArchiveTx cf op [String]
    shown column = map show <$> entries column

-- | A fresh directory, removed afterwards.
withTempDirectory :: (FilePath -> IO a) -> IO a
withTempDirectory = bracket makeDirectory removeDirectoryRecursive
  where
    makeDirectory = do
        base <- getTemporaryDirectory
        (path, h) <- openTempFile base "archive-test"
        hClose h
        removeFile path
        createDirectory path
        pure path

-- | Two texts equal line by line; the first difference is what is reported.
sameLines :: String -> String -> Expectation
sameLines got want = case [ (n, g, w)
                          | (n, g, w) <- zip3 [1 :: Int ..] (padded gotLines) (padded wantLines)
                          , g /= w
                          ] of
    [] -> pure ()
    (n, g, w) : _ ->
        expectationFailure
            ( "line "
                <> show n
                <> " differs\n  got:  "
                <> take 300 g
                <> "\n  want: "
                <> take 300 w
            )
  where
    gotLines = lines got
    wantLines = lines want
    size = max (length gotLines) (length wantLines)
    padded ls = take size (ls <> repeat "<missing>")

-- | Apply one fixture with the sizes of the side files once it was written.
applyWithSides :: ArchiveHandle -> Fixture -> SideLengths -> IO ()
applyWithSides handle fx sides = do
    records <- recorded
    case Map.lookup (fxName fx) records of
        Nothing -> fail ("no record of " <> fxName fx)
        Just r -> ahApply handle False (factsOf fx) (rcPredecessor r) sides

-- | A node that serves the fixtures: the block after a point is the fixture fetched after it.
fakeNode :: Map String Recorded -> [Fixture] -> NodeConnection
fakeNode records fixtures =
    NodeConnection $ \point ->
        pure $ case [ fxBlock fx
                    | fx <- fixtures
                    , Just r <- [Map.lookup (fxName fx) records]
                    , rcPredecessor r == point
                    ] of
            block : _ -> Right block
            [] -> Left (PredecessorUnknown point)

-- | The blocks of fixtures, each with the slot of the last of them as the tip.
fixtureBlocks :: [String] -> IO [(Block, Word64)]
fixtureBlocks names = do
    fixtures <- mapM fixture names
    let tip = maximum [bpSlot (bfPoint (factsOf fx)) | fx <- fixtures]
    pure [(fxBlock fx, tip) | fx <- fixtures]
