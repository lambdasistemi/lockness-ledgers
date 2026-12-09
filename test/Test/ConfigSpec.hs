{- |
Module      : Test.ConfigSpec
Description : What a scan refuses, and what it checks after every block
License     : Apache-2.0
-}
module Test.ConfigSpec (spec) where

import Control.Exception (try)
import Control.Monad (forM_, (>=>))
import Data.ByteString (ByteString)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (isInfixOf)
import Data.Set qualified as Set
import Lockness.Ledgers.Archive.Scan
import Lockness.Ledgers.Archive.Types
import System.Directory (doesFileExist, listDirectory)
import System.FilePath ((</>))
import Test.Archive (fixtureBlocks, withTempDirectory)
import Test.Hspec

config :: FilePath -> ScanConfig
config dir =
    ScanConfig
        { scNetworkMagic = 1
        , scSocket = dir </> "no-node.socket"
        , scDatabase = dir </> "db"
        , scOutputDir = dir
        , scStart = FromOrigin
        , scFilters = noFilters
        , scWindowStart = 0
        , scByronEpochSlots = 21600
        , scSecurityParam = 2160
        , scStabilityWindow = 129600
        , scStopAtTip = True
        , scDiskFloorBytes = 0
        , scFreeBytes = freeBytesOf
        , scLog = const (pure ())
        }

anAddress :: ByteString
anAddress = "an address"

-- | The free space a scan is told about, one answer per question, and how often it was asked.
scripted :: [Integer] -> IO (FilePath -> IO Integer, IO Int)
scripted answers = do
    remaining <- newIORef answers
    asked <- newIORef (0 :: Int)
    let ask _ = do
            modifyIORef' asked (+ 1)
            xs <- readIORef remaining
            case xs of
                x : rest -> modifyIORef' remaining (const rest) >> pure x
                [] -> pure (last answers)
    pure (ask, readIORef asked)

spec :: Spec
spec = do
    describe "the free space of the volume" $ do
        it "is read from the volume" $
            withTempDirectory $ \dir ->
                (freeBytesOf >=> (`shouldSatisfy` (> 0))) dir
        it
            "is refused when it is below the floor and accepted at a floor of zero"
            $ withTempDirectory
            $ \dir -> do
                checkFreeSpace (config dir)
                r <-
                    try (checkFreeSpace (config dir){scDiskFloorBytes = 10 ^ (18 :: Int)})
                r
                    `shouldSatisfy` either
                        (\e -> "free space" `isInfixOf` show (e :: IOError))
                        (const False)
        it
            "stops a scan that starts below the floor before it writes anything or publishes a summary"
            $ withTempDirectory
            $ \dir -> do
                r <- try (runScan (config dir){scDiskFloorBytes = 10 ^ (18 :: Int)})
                case r of
                    Left e -> show (e :: IOError) `shouldSatisfy` ("free space" `isInfixOf`)
                    Right _ -> expectationFailure "the scan reported a summary"
                listDirectory dir `shouldReturn` []
        it "is read before the start, after every commit and at the end" $
            withTempDirectory $ \dir -> do
                blocks <-
                    fixtureBlocks ["babbage-run-1", "babbage-run-2", "babbage-run-3"]
                (ask, asked) <- scripted [1000]
                summary <-
                    scanBlocks
                        (config dir){scDiskFloorBytes = 10, scFreeBytes = ask}
                        blocks
                ssBlocks summary `shouldBe` 3
                asked `shouldReturn` (1 + 3 + 1)
        it
            "stops a scan whose last commit crosses the floor, and publishes neither summary nor list"
            $ withTempDirectory
            $ \dir -> do
                blocks <-
                    fixtureBlocks ["babbage-run-1", "babbage-run-2", "babbage-run-3"]
                -- the start and the first two commits are above the floor, the third is below
                (ask, _) <- scripted [1000, 1000, 1000, 5]
                r <-
                    try
                        ( scanBlocks
                            (config dir){scDiskFloorBytes = 10, scFreeBytes = ask}
                            blocks
                        )
                case r of
                    Left e -> show (e :: IOError) `shouldSatisfy` ("free space" `isInfixOf`)
                    Right _ -> expectationFailure "the scan reported a summary"
                doesFileExist (dir </> "outputs-sample.txt") `shouldReturn` False
        it
            "stops a scan that crosses the floor only after the last commit, at the end"
            $ withTempDirectory
            $ \dir -> do
                blocks <- fixtureBlocks ["babbage-run-1", "babbage-run-2"]
                (ask, _) <- scripted [1000, 1000, 1000, 5]
                r <-
                    try
                        ( scanBlocks
                            (config dir){scDiskFloorBytes = 10, scFreeBytes = ask}
                            blocks
                        )
                r
                    `shouldSatisfy` either
                        (\e -> "free space" `isInfixOf` show (e :: IOError))
                        (const False)
                doesFileExist (dir </> "outputs-sample.txt") `shouldReturn` False

    describe "address filters" $ do
        let atAddress = noFilters{afAddresses = Set.singleton anAddress}
            point = FromPoint (BlockPoint 100 (mconcat (replicate 32 "\1")))
        it
            "are refused from a stated start point, where an output live at the start would be missed"
            $ withTempDirectory
            $ \dir ->
                validateScanConfig
                    (config dir){scStart = point, scFilters = atAddress}
                    `shouldSatisfy` either ("origin" `isInfixOf`) (const False)
        it "are accepted from the origin" $
            withTempDirectory $ \dir ->
                validateScanConfig (config dir){scFilters = atAddress}
                    `shouldBe` Right ()
        it "are not needed for policy filters from a stated start point" $
            withTempDirectory $ \dir ->
                validateScanConfig
                    (config dir)
                        { scStart = point
                        , scFilters = noFilters{afPolicies = Set.singleton "policy"}
                        }
                    `shouldBe` Right ()

    describe "the record of the scan configuration" $ do
        let atAddress = noFilters{afAddresses = Set.singleton anAddress}

        it
            "is kept by a database and a run with another configuration is refused, naming what differs"
            $ withTempDirectory
            $ \dir -> do
                blocks <- fixtureBlocks ["babbage-run-1", "babbage-run-2"]
                let first =
                        (config dir)
                            { scFilters = noFilters{afPolicies = Set.singleton "policy"}
                            }
                _ <- scanBlocks first (take 1 blocks)
                -- the same configuration resumes
                resumed <- scanBlocks first (drop 1 blocks)
                ssBlocks resumed `shouldBe` 1
                -- a new address filter, a new window and a new policy are each refused
                forM_
                    [
                        ( "addresses"
                        , first
                            { scFilters = (scFilters first){afAddresses = Set.singleton anAddress}
                            }
                        )
                    , ("change stream window start", first{scWindowStart = 77})
                    , ("policies", first{scFilters = noFilters})
                    ]
                    $ \(what, other) -> do
                        r <- try (scanBlocks other [])
                        r
                            `shouldSatisfy` either (\e -> what `isInfixOf` show (e :: IOError)) (const False)
        it
            "takes a database without a record as created from the origin without address filters"
            $ do
                let plain = recordOf (config "x")
                checkScanRecord Nothing True plain `shouldBe` Right ()
                checkScanRecord
                    Nothing
                    True
                    (recordOf (config "x"){scFilters = atAddress})
                    `shouldSatisfy` either ("no record" `isInfixOf`) (const False)
                checkScanRecord
                    Nothing
                    True
                    (recordOf (config "x"){scStart = FromPoint (BlockPoint 1 "h")})
                    `shouldSatisfy` either ("no record" `isInfixOf`) (const False)
                checkScanRecord
                    Nothing
                    False
                    (recordOf (config "x"){scFilters = atAddress})
                    `shouldBe` Right ()
