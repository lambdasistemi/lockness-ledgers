{-# LANGUAGE RankNTypes #-}

{- |
Module      : Lockness.Ledgers.Archive.Fetch
Description : A transaction by its identifier, through the index and the node
License     : Apache-2.0

The index gives the block that holds a transaction and the block
before it. The node serves no block by identifier over node-to-client,
so the block is read by intersecting at the block before it and taking
the next one; the transaction is then taken from that block at its
recorded position. A block or a position that is not the one the index
recorded is refused.
-}
module Lockness.Ledgers.Archive.Fetch
    ( -- * Reading the archive
      ArchiveReader (..)
    , archiveReader
    , withArchiveReader

      -- * Fetching
    , FetchedTx (..)
    , FetchTimings (..)
    , FetchRefusal (..)
    , fetchTransaction
    ) where

import Control.Exception (evaluate)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Word (Word64)
import Database.KV.Cursor (Entry (..), lastEntry, nextEntry, seekKey)
import Database.KV.Transaction (RunTransaction (..), iterating, query)
import GHC.Clock (getMonotonicTime)
import Lockness.Ledgers.Archive.Columns
    ( ArchiveTx
    , AssetTxKey (..)
    , BlockRow (..)
    , Cols (..)
    , TxLocation (..)
    , withArchive
    )
import Lockness.Ledgers.Archive.Extract (extractBlockFacts)
import Lockness.Ledgers.Archive.Node
    ( NodeConnection (..)
    , NodeRefusal
    )
import Lockness.Ledgers.Archive.Types
    ( BlockFacts (..)
    , BlockPoint (..)
    , OutputRef
    , TxFact (..)
    , TxId (..)
    )

-- | What the archive database answers, read-only.
data ArchiveReader = ArchiveReader
    { readTxLocation :: TxId -> IO (Maybe TxLocation)
    , readBlockRow :: Word64 -> IO (Maybe BlockRow)
    , readSpentBy :: OutputRef -> IO (Maybe TxId)
    , readAssetsOfPolicy :: ByteString -> IO [AssetTxKey]
    -- ^ Every asset movement of a policy, in key order.
    , readTxIdAtOrAfter :: TxId -> IO (Maybe TxId)
    -- ^ The first indexed transaction identifier that is not below a key.
    , readNewestPoint :: IO (Maybe BlockPoint)
    -- ^ The newest block the archive holds.
    }

-- | Read the archive through a way of running transactions on it.
archiveReader
    :: (forall a. (forall cf op. ArchiveTx cf op a) -> IO a)
    -> ArchiveReader
archiveReader run =
    ArchiveReader
        { readTxLocation = \txId -> run (query TxIndexCol txId)
        , readBlockRow = \slot -> run (query BlocksCol slot)
        , readSpentBy = \ref -> run (query SpentByCol ref)
        , readAssetsOfPolicy = \policy ->
            run
                ( iterating AssetTxsCol $
                    seekKey (AssetTxKey policy BS.empty 0 (TxId (BS.replicate 32 0)))
                        >>= collect policy
                )
        , readTxIdAtOrAfter = \key ->
            run (iterating TxIndexCol (fmap entryKey <$> seekKey key))
        , readNewestPoint =
            run
                ( iterating BlocksCol $
                    fmap
                        ( \Entry{entryKey = slot, entryValue = row} ->
                            BlockPoint slot (brHash row)
                        )
                        <$> lastEntry
                )
        }
  where
    collect _ Nothing = pure []
    collect policy (Just Entry{entryKey = key})
        | atkPolicy key == policy = (key :) <$> (nextEntry >>= collect policy)
        | otherwise = pure []

-- | Open the database at a path and read it.
withArchiveReader :: FilePath -> (ArchiveReader -> IO a) -> IO a
withArchiveReader path action =
    withArchive path $ \runner ->
        action (archiveReader (\q -> runTransaction runner q))

-- | Why a transaction was not given.
data FetchRefusal
    = -- | The index holds no such transaction.
      UnknownTransaction TxId
    | -- | The index points at a block it holds no row for.
      IndexInconsistent TxId
    | -- | The node did not give the block.
      BlockNotServed BlockPoint NodeRefusal
    | -- | The node gave another block than the one recorded.
      WrongBlock BlockPoint BlockPoint
    | -- | The block holds another transaction at the recorded position.
      NotInBlock TxId
    | -- | The validity the index recorded is not the block's.
      ValidityDiffers TxId
    deriving stock (Eq, Show)

-- | Where the time of a fetch went, in seconds.
data FetchTimings = FetchTimings
    { ftmIndex :: Double
    , ftmBlock :: Double
    , ftmExtract :: Double
    }
    deriving stock (Eq, Show)

-- | A transaction as the block carries it.
data FetchedTx = FetchedTx
    { ftxId :: TxId
    , ftxBytes :: ByteString
    , ftxValid :: Bool
    , ftxLocation :: TxLocation
    , ftxFact :: TxFact
    , ftxTimings :: FetchTimings
    }
    deriving stock (Show)

-- | Fetch a transaction by its identifier.
fetchTransaction
    :: ArchiveReader
    -> NodeConnection
    -> TxId
    -> IO (Either FetchRefusal FetchedTx)
fetchTransaction reader node txId = do
    t0 <- getMonotonicTime
    location <- readTxLocation reader txId
    case location of
        Nothing -> pure (Left (UnknownTransaction txId))
        Just loc -> do
            row <- readBlockRow reader (tlSlot loc)
            t1 <- getMonotonicTime
            case row of
                Nothing -> pure (Left (IndexInconsistent txId))
                Just r -> do
                    let expected = BlockPoint (tlSlot loc) (tlBlockHash loc)
                    served <- readBlockAfter node (brPredecessor r)
                    t2 <- getMonotonicTime
                    case served of
                        Left refusal -> pure (Left (BlockNotServed expected refusal))
                        Right block -> do
                            let facts = extractBlockFacts block
                                got = bfPoint facts
                            _ <- evaluate (length (bfTxs facts))
                            t3 <- getMonotonicTime
                            pure $
                                if got /= expected
                                    then Left (WrongBlock expected got)
                                    else case drop (fromIntegral (tlPosition loc)) (bfTxs facts) of
                                        tx : _
                                            | tfId tx == txId && tfValid tx /= tlValid loc ->
                                                Left (ValidityDiffers txId)
                                            | tfId tx == txId ->
                                                Right
                                                    FetchedTx
                                                        { ftxId = txId
                                                        , ftxBytes = tfBytes tx
                                                        , ftxValid = tfValid tx
                                                        , ftxLocation = loc
                                                        , ftxFact = tx
                                                        , ftxTimings =
                                                            FetchTimings
                                                                (t1 - t0)
                                                                (t2 - t1)
                                                                (t3 - t2)
                                                        }
                                        _ -> Left (NotInBlock txId)
