{- |
Module      : Test.ConfigSpec
Description : What a scan refuses before it touches anything
License     : Apache-2.0
-}
module Test.ConfigSpec (spec) where

import Control.Exception (try)
import Data.ByteString (ByteString)
import Data.List (isInfixOf)
import Data.Set qualified as Set
import Lockness.Ledgers.Archive.Scan
import Lockness.Ledgers.Archive.Types
import System.Directory (listDirectory)
import System.FilePath ((</>))
import Test.Archive (withTempDirectory)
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
        , scLog = const (pure ())
        }

anAddress :: ByteString
anAddress = "an address"

spec :: Spec
spec = do
    describe "the free space of the volume" $ do
        it "is checked before the first block and then every 256 blocks" $ do
            map dueForSpaceCheck [0, 1, 255, 256, 257, 512]
                `shouldBe` [True, False, False, True, False, True]
        it
            "is refused when it is below the floor and accepted at a floor of zero"
            $ withTempDirectory
            $ \dir -> do
                checkFreeSpace dir 0
                r <- try (checkFreeSpace dir (10 ^ (18 :: Int)))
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
