{- |
Module      : Test.LineageSpec
Description : Walks, readbacks and replays over a real lineage
License     : Apache-2.0

The blocks are four consecutive blocks of preprod that hold the whole
life of one thread token of the Singular registry: its mint and three
moves.
-}
module Test.LineageSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base16 qualified as Base16
import Data.Map.Strict qualified as Map
import Database.KV.Transaction (insert)
import Lockness.Ledgers.Archive.Columns
import Lockness.Ledgers.Archive.Fetch
import Lockness.Ledgers.Archive.Lineage
import Lockness.Ledgers.Archive.Node
    ( NodeConnection (..)
    , NodeRefusal (..)
    )
import Lockness.Ledgers.Archive.Scan
import Lockness.Ledgers.Archive.Types
import System.FilePath ((</>))
import Test.Archive
import Test.Fixtures
import Test.Hspec
import Test.Independent

blocksOfLineage :: [String]
blocksOfLineage = ["lineage-1", "lineage-2", "lineage-3", "lineage-4"]

unhex :: ByteString -> ByteString
unhex = either error id . Base16.decode

-- | The thread token followed: the registry policy and a name.
token :: (ByteString, ByteString)
token =
    ( unhex "64adbd9cd944738680f670cbd0456294951b20ac12eb1f3ebeb0dc88"
    , unhex
        "de7e424a988efea4c02a178947ced9dc6215a05a4bb31a93b5dcb476b65c3a7c"
    )

spec :: Spec
spec = describe "lineage walks, readbacks and replays" $ do
    fixtures <- runIO (mapM fixture blocksOfLineage)
    records <- runIO recorded
    let node = fakeNode records fixtures
        txsOf fx = exTxs (expectedOf fx)
        allTxs = concatMap txsOf fixtures
        slotOfTx t =
            head'
                [ bpSlot (rcPoint (records Map.! fxName fx))
                | fx <- fixtures
                , t `elem` map etId (txsOf fx)
                ]
        carries o = token `elem` eoAssets o
        -- the last transaction that creates an output carrying the token
        lastMover =
            last [t | t <- allTxs, any carries (etOutputs t)]
        liveIndex = head' [ix | (ix, o) <- zip [0 ..] (etOutputs lastMover), carries o]
        start = OutputRef (TxId (etId lastMover)) liveIndex
        -- the chain back to the mint, read from the bytes alone
        chainBack t =
            if any (\(p, n, _) -> (p, n) == token) (etMint t)
                then [t]
                else
                    t
                        : case [ prev
                               | (txid, ix) <- etInputs t
                               , prev <- allTxs
                               , etId prev == txid
                               , carries (etOutputs prev !! fromIntegral ix)
                               ] of
                            prev : _ -> chainBack prev
                            [] -> []
        expectedChain = chainBack lastMover
        movers =
            [ t
            | t <- allTxs
            , etValid t
            , any carries (etOutputs t)
                || any (\(p, n, _) -> (p, n) == token) (etMint t)
            ]
        withLineage action =
            withTempDirectory $ \dir -> do
                withArchiveHandle (dir </> "db") noFilters 2160 $ \handle ->
                    applyBlocks handle False fixtures
                withArchiveReader (dir </> "db") (action dir)

    it
        "has a lineage of three transactions back from the live output, and a fourth that burns the token"
        $ do
            length expectedChain `shouldBe` 3
            length movers `shouldBe` 4

    describe "walkLineage" $ do
        it "follows the token back to its mint, every link as the blocks say" $
            withLineage $ \_ reader -> do
                walk <- walkLineage reader node start
                lwOutcome walk `shouldBe` ReachedMint
                map (unTxId . llTx) (lwLinks walk) `shouldBe` map etId expectedChain
                map llSlot (lwLinks walk)
                    `shouldBe` map (slotOfTx . etId) expectedChain
                lwAsset walk `shouldBe` Just (uncurry AssetId token)
                lwBytes walk `shouldBe` sum (map (BS.length . etBytes) expectedChain)
                forM_ (zip (lwLinks walk) (drop 1 (lwLinks walk))) $ \(_, older) ->
                    llFollowed older `shouldSatisfy` maybe False ((== llTx older) . orTx)
        it "stops with the reason when a block of the lineage is not served" $
            withLineage $ \_ reader -> do
                let missing = fakeNode records (filter ((/= "lineage-2") . fxName) fixtures)
                walk <- walkLineage reader missing start
                lwOutcome walk `shouldSatisfy` \o -> case o of
                    Broken (LinkRefused (BlockNotServed _ _)) -> True
                    _ -> False
                length (lwLinks walk) `shouldSatisfy` (< length expectedChain)
        it
            "stops when the spending transaction recorded for a followed output is another"
            $ withTempDirectory
            $ \dir -> do
                let older = expectedChain !! 1
                    followedRef =
                        head'
                            [ OutputRef (TxId txid) (fromIntegral ix)
                            | (txid, ix) <- etInputs lastMover
                            , txid == etId older
                            ]
                withArchiveHandle (dir </> "db") noFilters 2160 $ \handle -> do
                    applyBlocks handle False fixtures
                    ahRead handle (insert SpentByCol followedRef (TxId (etId older)))
                withArchiveReader (dir </> "db") $ \reader -> do
                    walk <- walkLineage reader node start
                    lwOutcome walk
                        `shouldBe` Broken
                            ( NotSpentBy
                                followedRef
                                (TxId (etId lastMover))
                                (Just (TxId (etId older)))
                            )
        it "stops at a transaction whose validity differs from the block's" $
            withTempDirectory $ \dir -> do
                let older = expectedChain !! 1
                    slot = slotOfTx (etId older)
                    hash =
                        head'
                            [ bpHash (rcPoint (records Map.! fxName fx))
                            | fx <- fixtures
                            , etId older `elem` map etId (txsOf fx)
                            ]
                    position =
                        head'
                            [ p | fx <- fixtures, (p, t) <- zip [0 ..] (txsOf fx), etId t == etId older
                            ]
                withArchiveHandle (dir </> "db") noFilters 2160 $ \handle -> do
                    applyBlocks handle False fixtures
                    ahRead
                        handle
                        ( insert
                            TxIndexCol
                            (TxId (etId older))
                            (TxLocation slot hash position False)
                        )
                withArchiveReader (dir </> "db") $ \reader -> do
                    walk <- walkLineage reader node start
                    lwOutcome walk `shouldSatisfy` \o -> case o of
                        Broken (LinkRefused (ValidityDiffers _)) -> True
                        _ -> False
        it
            "refuses a start that is unknown, has no such output or carries no asset"
            $ withLineage
            $ \_ reader -> do
                let unknown = OutputRef (TxId (mconcat (replicate 32 "\2"))) 0
                    beyond = OutputRef (TxId (etId lastMover)) 99
                    plain =
                        head'
                            [ OutputRef (TxId (etId t)) (fromIntegral ix)
                            | t <- allTxs
                            , (ix, o) <- zip [0 :: Int ..] (etOutputs t)
                            , null (eoAssets o)
                            ]
                outcomes <-
                    mapM
                        (fmap lwOutcome . walkLineage reader node)
                        [unknown, beyond, plain]
                outcomes
                    `shouldBe` [ Broken (LinkRefused (UnknownTransaction (orTx unknown)))
                               , Broken (NoSuchOutput beyond)
                               , Broken (NoAsset plain)
                               ]

    describe "checkpointReadback" $ do
        it "reads the output back with its sizes" $
            withLineage $ \_ reader -> do
                result <- checkpointReadback reader node start
                let output = etOutputs lastMover !! fromIntegral liveIndex
                case result of
                    Left broken -> expectationFailure (show broken)
                    Right summary -> do
                        rbOutput summary `shouldBe` start
                        rbOutputBytes summary `shouldBe` fromIntegral (eoSize output)
                        rbTxBytes summary `shouldBe` BS.length (etBytes lastMover)
                        rbAssets summary `shouldBe` length (eoAssets output)
        it "reads nothing back when the block is not served" $
            withLineage $ \_ reader -> do
                let empty = NodeConnection (\p -> pure (Left (NoBlockAfter p)))
                result <- checkpointReadback reader empty start
                result `shouldSatisfy` \r -> case r of
                    Left (LinkRefused (BlockNotServed _ _)) -> True
                    _ -> False

    describe "replayLineageSet" $ do
        it "replays every transaction of every asset of the policy, complete" $
            withLineage $ \_ reader -> do
                summary <- replayLineageSet reader node (fst token)
                rsComplete summary `shouldBe` True
                rsIssues summary `shouldBe` []
                rsTransactions summary `shouldBe` length movers
                rsAssets summary `shouldBe` 1
                rsBytes summary
                    `shouldBe` sum (map (BS.length . etBytes) movers)
        it "is not complete when a block of the lineage is not served" $
            withLineage $ \_ reader -> do
                let missing = fakeNode records (filter ((/= "lineage-3") . fxName) fixtures)
                summary <- replayLineageSet reader missing (fst token)
                rsComplete summary `shouldBe` False
                rsIssues summary
                    `shouldSatisfy` any (\i -> case i of ReplayRefused _ _ -> True; _ -> False)
        it "is not complete for a policy the index does not hold" $
            withLineage $ \_ reader -> do
                summary <-
                    replayLineageSet
                        reader
                        node
                        (unhex "00000000000000000000000000000000000000000000000000000001")
                rsComplete summary `shouldBe` False
                rsTransactions summary `shouldBe` 0
  where
    head' (x : _) = x
    head' [] = error "head'"
