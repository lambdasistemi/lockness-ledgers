{- |
Module      : Lockness.Services.Archive.Lineage
Description : Walks, readbacks and replays of an asset's transactions
License     : Apache-2.0

A lineage is the chain of transactions that carried one asset from its
mint to a live output. Every link is checked: the output followed is
spent by the transaction that follows it, the transaction is valid and
hashes to its identifier (the fetch checks that), and the asset is in
the output the walk follows. A link that cannot be checked or is broken
ends the walk with the reason; it is never skipped.
-}
module Lockness.Services.Archive.Lineage
    ( -- * Walking back to the mint
      LineageWalk (..)
    , LineageLink (..)
    , LineageOutcome (..)
    , LineageBreak (..)
    , walkLineage

      -- * Reading a checkpoint back
    , ReadbackSummary (..)
    , checkpointReadback

      -- * Replaying every lineage of a policy
    , ReplaySummary (..)
    , ReplayIssue (..)
    , replayLineageSet
    ) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.List (sort, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Word (Word64)
import GHC.Clock (getMonotonicTime)
import Lockness.Services.Archive.Columns
    ( AssetTxKey (..)
    , TxLocation (..)
    )
import Lockness.Services.Archive.Fetch
    ( ArchiveReader (..)
    , FetchRefusal (..)
    , FetchedTx (..)
    , fetchTransaction
    )
import Lockness.Services.Archive.Node (NodeConnection)
import Lockness.Services.Archive.Types

-- | One transaction of a lineage and the output the walk followed into it.
data LineageLink = LineageLink
    { llTx :: TxId
    , llSlot :: Word64
    , llFollowed :: Maybe OutputRef
    -- ^ The output of this transaction that the newer link spends; nothing for the start.
    }
    deriving stock (Eq, Show)

-- | Why a walk stopped before the mint.
data LineageBreak
    = -- | A transaction could not be fetched.
      LinkRefused FetchRefusal
    | -- | The start output is not an output of its transaction.
      NoSuchOutput OutputRef
    | -- | The start output carries no asset.
      NoAsset OutputRef
    | -- | The spent-by entry of an output is not the transaction that follows it.
      NotSpentBy OutputRef TxId (Maybe TxId)
    | -- | A transaction in the lineage is not valid.
      InvalidLink TxId
    | -- | No input of a transaction carries the asset.
      NoCarrier TxId
    deriving stock (Eq, Show)

-- | How a walk ended.
data LineageOutcome
    = ReachedMint
    | Broken LineageBreak
    deriving stock (Eq, Show)

-- | A walk from a live output back to the mint of its asset.
data LineageWalk = LineageWalk
    { lwStart :: OutputRef
    , lwAsset :: Maybe AssetId
    , lwLinks :: [LineageLink]
    -- ^ Newest first.
    , lwOutcome :: LineageOutcome
    , lwSeconds :: Double
    , lwBytes :: Int
    -- ^ Bytes of the transactions fetched.
    }
    deriving stock (Eq, Show)

{- | Walk back from an output to the mint of the first asset it carries
(by policy, then name). At each transaction the first input, in the
order of the transaction, whose output carries the asset is followed.
-}
walkLineage
    :: ArchiveReader
    -> NodeConnection
    -> OutputRef
    -> IO LineageWalk
walkLineage reader node start = do
    t0 <- getMonotonicTime
    first <- fetchTransaction reader node (orTx start)
    (links, asset, outcome, bytes) <- case first of
        Left refusal -> pure ([], Nothing, Broken (LinkRefused refusal), 0)
        Right fetched ->
            case drop (fromIntegral (orIndex start)) (tfOutputs (ftxFact fetched)) of
                out : _
                    | ftxValid fetched ->
                        case sort (ofAssets out) of
                            asset : _ -> do
                                (links, outcome, bytes) <-
                                    follow asset fetched Nothing [] (BS.length (ftxBytes fetched))
                                pure (links, Just asset, outcome, bytes)
                            [] ->
                                pure
                                    ([], Nothing, Broken (NoAsset start), BS.length (ftxBytes fetched))
                _ ->
                    pure
                        ( []
                        , Nothing
                        , Broken (NoSuchOutput start)
                        , BS.length (ftxBytes fetched)
                        )
    t1 <- getMonotonicTime
    pure (LineageWalk start asset (reverse links) outcome (t1 - t0) bytes)
  where
    follow asset fetched via acc bytes = do
        let tx = ftxFact fetched
            link =
                LineageLink
                    (tfId tx)
                    (tlSlot (ftxLocation fetched))
                    via
            acc' = link : acc
        if not (ftxValid fetched)
            then pure (acc', Broken (InvalidLink (tfId tx)), bytes)
            else
                if asset `elem` tfMint tx
                    then pure (acc', ReachedMint, bytes)
                    else do
                        found <- carrier asset tx (tfInputs tx) Nothing
                        case found of
                            Left broken -> pure (acc', Broken broken, bytes)
                            Right (input, previous) -> do
                                spentBy <- readSpentBy reader input
                                if spentBy /= Just (tfId tx)
                                    then pure (acc', Broken (NotSpentBy input (tfId tx) spentBy), bytes)
                                    else
                                        follow
                                            asset
                                            previous
                                            (Just input)
                                            acc'
                                            (bytes + BS.length (ftxBytes previous))
    -- the first input whose output carries the asset; an input that cannot be
    -- fetched is remembered, and if none carries the asset it is the reason
    carrier asset tx inputs unavailable = case inputs of
        [] -> pure (Left (maybe (NoCarrier (tfId tx)) LinkRefused unavailable))
        input : rest -> do
            fetched <- fetchTransaction reader node (orTx input)
            case fetched of
                Left refusal -> carrier asset tx rest (Just (moreTelling refusal unavailable))
                Right previous ->
                    case drop (fromIntegral (orIndex input)) (tfOutputs (ftxFact previous)) of
                        out : _
                            | ftxValid previous
                            , asset `elem` ofAssets out ->
                                pure (Right (input, previous))
                        _ -> carrier asset tx rest unavailable

-- | What reading a checkpoint output back cost.
data ReadbackSummary = ReadbackSummary
    { rbOutput :: OutputRef
    , rbOutputBytes :: Word64
    , rbTxBytes :: Int
    , rbAssets :: Int
    , rbSeconds :: Double
    }
    deriving stock (Eq, Show)

-- | Read an output back from the archive: fetch its transaction and take it.
checkpointReadback
    :: ArchiveReader
    -> NodeConnection
    -> OutputRef
    -> IO (Either LineageBreak ReadbackSummary)
checkpointReadback reader node checkpoint = do
    t0 <- getMonotonicTime
    fetched <- fetchTransaction reader node (orTx checkpoint)
    t1 <- getMonotonicTime
    pure $ case fetched of
        Left refusal -> Left (LinkRefused refusal)
        Right tx ->
            case drop (fromIntegral (orIndex checkpoint)) (tfOutputs (ftxFact tx)) of
                out : _
                    | ftxValid tx ->
                        Right
                            ReadbackSummary
                                { rbOutput = checkpoint
                                , rbOutputBytes = fromIntegral (ofSize out)
                                , rbTxBytes = BS.length (ftxBytes tx)
                                , rbAssets = length (ofAssets out)
                                , rbSeconds = t1 - t0
                                }
                _ -> Left (NoSuchOutput checkpoint)

-- | What is wrong with a replay.
data ReplayIssue
    = -- | A transaction of an asset could not be fetched.
      ReplayRefused TxId FetchRefusal
    | -- | A transaction after the first spends nothing of the asset's earlier transactions.
      ReplayGap AssetId TxId
    | -- | A transaction of an asset is not valid.
      ReplayInvalid AssetId TxId
    | -- | The first indexed transaction of an asset does not mint it: no valid
      -- transaction with a positive quantity in its mint field; the replay
      -- began after the mint, or the index lacks it.
      ReplayNoMint AssetId TxId
    deriving stock (Eq, Show)

-- | A replay of every transaction of every asset of a policy.
data ReplaySummary = ReplaySummary
    { rsAssets :: Int
    , rsTransactions :: Int
    , rsBytes :: Int
    , rsIssues :: [ReplayIssue]
    , rsComplete :: Bool
    , rsSeconds :: Double
    }
    deriving stock (Eq, Show)

{- | Fetch every transaction that moved any asset of a policy, put them in
the order of the chain (slot, then position in the block), and check that
the first of each asset mints it and that each one after it spends an
output of an earlier one that carries the asset, or mints more. The replay
is complete only when every fetch succeeded, the first transaction of every
asset mints it and every link holds.
-}
replayLineageSet
    :: ArchiveReader
    -> NodeConnection
    -> ByteString
    -> IO ReplaySummary
replayLineageSet reader node policy = do
    t0 <- getMonotonicTime
    keys <- readAssetsOfPolicy reader policy
    let byAsset :: Map AssetId [(Word64, TxId)]
        byAsset =
            Map.map sort $
                Map.fromListWith
                    (<>)
                    [ (AssetId (atkPolicy k) (atkName k), [(atkSlot k, atkTx k)])
                    | k <- keys
                    ]
    results <- mapM replayAsset (Map.toList byAsset)
    t1 <- getMonotonicTime
    let issues = concatMap fst results
        transactions = sum (map length (Map.elems byAsset))
        bytes = sum (map snd results)
    pure
        ReplaySummary
            { rsAssets = Map.size byAsset
            , rsTransactions = transactions
            , rsBytes = bytes
            , rsIssues = issues
            , rsComplete = null issues && transactions > 0
            , rsSeconds = t1 - t0
            }
  where
    replayAsset (asset, moves) = do
        fetched <-
            mapM
                (\(_, txId) -> (,) txId <$> fetchTransaction reader node txId)
                moves
        let refused = [ReplayRefused txId refusal | (txId, Left refusal) <- fetched]
            ordered = sortOn chainOrder [tx | (_, Right tx) <- fetched]
        pure
            ( refused <> checkLinks asset (null refused) ordered []
            , sum (BS.length . ftxBytes <$> ordered)
            )
    chainOrder tx = (tlSlot (ftxLocation tx), tlPosition (ftxLocation tx))
    checkLinks _ _ [] _ = []
    checkLinks asset whole (tx : rest) earlier =
        let fact = ftxFact tx
            txId = tfId fact
            carried =
                [ OutputRef (tfId f) ix
                | f <- earlier
                , (ix, o) <- zip [0 ..] (tfOutputs f)
                , asset `elem` ofAssets o
                ]
            linked = any (`elem` carried) (tfInputs fact)
            minted =
                ftxValid tx
                    && asset `elem` tfMint fact
                    && asset `notElem` tfBurned fact
         in [ReplayInvalid asset txId | not (ftxValid tx)]
                <> [ReplayNoMint asset txId | null earlier, whole, not minted]
                <> [ReplayGap asset txId | not (null earlier), not linked, not minted]
                <> checkLinks asset whole rest (fact : earlier)

{- | Of two reasons a transaction was not given, the one that says more:
a transaction the index does not hold may be any unrelated input, a block
the node did not serve is the failure of a link.
-}
moreTelling :: FetchRefusal -> Maybe FetchRefusal -> FetchRefusal
moreTelling new Nothing = new
moreTelling new (Just old) = case (new, old) of
    (UnknownTransaction _, _) -> old
    _ -> new
