{- |
Module      : Test.FetchSpec
Description : A transaction by its identifier, through the index and the node
License     : Apache-2.0
-}
module Test.FetchSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString qualified as BS
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Map.Strict qualified as Map
import Database.KV.Transaction (insert)
import Lockness.Services.Archive.Columns
import Lockness.Services.Archive.Extract (extractBlockFacts)
import Lockness.Services.Archive.Fetch
import Lockness.Services.Archive.Node
    ( NodeConnection (..)
    , NodeRefusal (..)
    )
import Lockness.Services.Archive.Scan
import Lockness.Services.Archive.Types
import System.FilePath ((</>))
import System.IO.Unsafe (unsafePerformIO)
import Test.Archive
import Test.Cbor (arrayItems)
import Test.Fixtures
import Test.Hspec
import Test.Independent

run :: [String]
run =
    ["babbage-run-1", "babbage-run-2", "babbage-run-3", "babbage-run-4"]

spec :: Spec
spec = describe "fetching a transaction by its identifier" $ do
    runFixtures <- runIO (mapM fixture run)
    records <- runIO recorded
    mainnet <- runIO (fixture "byron-three-tx-mainnet")
    let node = fakeNode records runFixtures
        txsOf fx = exTxs (expectedOf fx)
        located fx = records Map.! fxName fx
        -- a database holding the run, read afterwards
        withRun action =
            withTempDirectory $ \dir -> do
                withArchiveHandle (dir </> "db") noFilters 2160 $ \handle ->
                    applyBlocks handle False runFixtures
                withArchiveReader (dir </> "db") (action dir)

    it
        "gives every transaction as its block carries it, and its body hashes to its identifier"
        $ withRun
        $ \_ reader ->
            forM_ runFixtures $ \fx ->
                forM_ (zip [0 ..] (txsOf fx)) $ \(position, want) -> do
                    result <- fetchTransaction reader node (TxId (etId want))
                    case result of
                        Left refusal -> expectationFailure (show refusal)
                        Right got -> do
                            ftxBytes got `shouldBe` etBytes want
                            ftxValid got `shouldBe` etValid want
                            tlPosition (ftxLocation got) `shouldBe` position
                            tlSlot (ftxLocation got) `shouldBe` bpSlot (rcPoint (located fx))
                            blake2b (arrayItems (ftxBytes got) !! 0) `shouldBe` unTxId (ftxId got)
                            let FetchTimings index block extract = ftxTimings got
                            [index, block, extract] `shouldSatisfy` all (>= 0)

    it
        "ends the extraction stage after the identifier and the bytes of the transaction have been worked out"
        $ withRun
        $ \_ reader -> do
            -- a clock that only the work of a stage moves: what is worked out
            -- after a stamp is charged to no stage
            ticks <- newIORef (0 :: Double)
            let clock = readIORef ticks
                worked amount x = unsafePerformIO (modifyIORef' ticks (+ amount) >> pure x)
                slowly block =
                    let facts = extractBlockFacts block
                     in facts
                            { bfTxs =
                                [ tx
                                    { tfId = worked 100 (tfId tx)
                                    , tfBytes = worked 10 (tfBytes tx)
                                    }
                                | tx <- bfTxs facts
                                ]
                            }
                want = txsOf (head' runFixtures) !! 1
            result <-
                fetchTransactionWith clock slowly reader node (TxId (etId want))
            case result of
                Left refusal -> expectationFailure (show refusal)
                Right got -> do
                    ftxTimings got `shouldBe` FetchTimings 0 0 110
                    readIORef ticks `shouldReturn` 110

    it "refuses an identifier the index does not hold" $
        withRun $ \_ reader -> do
            let unknown = TxId (mconcat (replicate 32 "\1"))
            (refusalOf <$> fetchTransaction reader node unknown)
                `shouldReturn` Just (UnknownTransaction unknown)

    it "refuses when the node does not serve the block" $
        withRun $ \_ reader -> do
            let want = head' (txsOf (head' runFixtures))
                empty = NodeConnection (\p -> pure (Left (NoBlockAfter p)))
            result <- fetchTransaction reader empty (TxId (etId want))
            case result of
                Left (BlockNotServed point (NoBlockAfter _)) ->
                    point `shouldBe` rcPoint (located (head' runFixtures))
                other -> expectationFailure (either show (const "a transaction") other)

    it "refuses a block that is not the one recorded" $
        withRun $ \_ reader -> do
            let want = head' (txsOf (head' runFixtures))
                other = NodeConnection (\_ -> pure (Right (fxBlock (runFixtures !! 1))))
            result <- fetchTransaction reader other (TxId (etId want))
            result `shouldSatisfy` \r -> case r of
                Left (WrongBlock expected got) ->
                    expected == rcPoint (located (head' runFixtures))
                        && got == rcPoint (located (runFixtures !! 1))
                _ -> False

    it
        "refuses a recorded position that holds another transaction, and a validity the block does not have"
        $ withTempDirectory
        $ \dir -> do
            let first = head' (txsOf (head' runFixtures))
                second = txsOf (head' runFixtures) !! 1
                slot = bpSlot (rcPoint (located (head' runFixtures)))
                hash = bpHash (rcPoint (located (head' runFixtures)))
            withArchiveHandle (dir </> "db") noFilters 2160 $ \handle -> do
                applyBlocks handle False runFixtures
                ahRead handle $ do
                    insert
                        TxIndexCol
                        (TxId (etId first))
                        (TxLocation slot hash 1 (etValid first))
                    insert
                        TxIndexCol
                        (TxId (etId second))
                        (TxLocation slot hash 1 (not (etValid second)))
            withArchiveReader (dir </> "db") $ \reader -> do
                (refusalOf <$> fetchTransaction reader node (TxId (etId first)))
                    `shouldReturn` Just (NotInBlock (TxId (etId first)))
                (refusalOf <$> fetchTransaction reader node (TxId (etId second)))
                    `shouldReturn` Just (ValidityDiffers (TxId (etId second)))

    it
        "gives the first indexed identifier at or after a key, nothing after the last, and the newest block"
        $ withRun
        $ \_ reader -> do
            let ids = [etId t | fx <- runFixtures, t <- txsOf fx]
            readTxIdAtOrAfter reader (TxId (BS.replicate 32 0))
                `shouldReturn` Just (TxId (minimum ids))
            readTxIdAtOrAfter reader (TxId (minimum ids))
                `shouldReturn` Just (TxId (minimum ids))
            readTxIdAtOrAfter reader (TxId (BS.replicate 32 255))
                `shouldReturn` Nothing
            readNewestPoint reader
                `shouldReturn` Just (rcPoint (located (runFixtures !! 3)))
    it
        "reads the block after the origin when the first block recorded follows nothing"
        $ withTempDirectory
        $ \dir -> do
            let want = head' (txsOf mainnet)
                atOrigin = NodeConnection $ \p ->
                    pure
                        ( if p == AtOrigin
                            then Right (fxBlock mainnet)
                            else Left (PredecessorUnknown p)
                        )
            withArchiveHandle (dir </> "db") noFilters 2160 $ \handle ->
                ahApply handle False (factsOf mainnet) AtOrigin (SideLengths 0 0)
            withArchiveReader (dir </> "db") $ \reader -> do
                result <- fetchTransaction reader atOrigin (TxId (etId want))
                fmap ftxBytes result `shouldBe` Right (etBytes want)
  where
    head' (x : _) = x
    head' [] = error "head'"
    refusalOf = either Just (const Nothing)
