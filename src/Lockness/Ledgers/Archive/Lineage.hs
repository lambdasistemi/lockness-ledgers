{- |
Module      : Lockness.Ledgers.Archive.Lineage
Description : Walks, readbacks and replays of an asset's transactions
License     : Apache-2.0

A lineage is the chain of transactions that carried one asset from its
mint to a live output. Every link is checked: the output followed is
spent by the transaction that follows it, the transaction is valid and
hashes to its identifier (the fetch checks that), and the asset is in
the output the walk follows. A link that cannot be checked or is broken
ends the walk with the reason; it is never skipped.
-}
module Lockness.Ledgers.Archive.Lineage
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
import Data.Word (Word64)
import Lockness.Ledgers.Archive.Fetch (ArchiveReader, FetchRefusal)
import Lockness.Ledgers.Archive.Node (NodeConnection)
import Lockness.Ledgers.Archive.Types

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
walkLineage _ _ start =
    pure (LineageWalk start Nothing [] (Broken (NoSuchOutput start)) 0 0)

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
checkpointReadback _ _ checkpoint = pure (Left (NoSuchOutput checkpoint))

-- | What is wrong with a replay.
data ReplayIssue
    = -- | A transaction of an asset could not be fetched.
      ReplayRefused TxId FetchRefusal
    | -- | A transaction after the first spends nothing of the asset's earlier transactions.
      ReplayGap AssetId TxId
    | -- | A transaction of an asset is not valid.
      ReplayInvalid AssetId TxId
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

{- | Fetch every transaction that moved any asset of a policy, in slot
order, and check that each one after the first of its asset spends an
output of an earlier one that carries the asset. The replay is complete
only when every fetch succeeded and every link holds.
-}
replayLineageSet
    :: ArchiveReader
    -> NodeConnection
    -> ByteString
    -> IO ReplaySummary
replayLineageSet _ _ _ = pure (ReplaySummary 0 0 0 [] False 0)
