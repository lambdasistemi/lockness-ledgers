{-# LANGUAGE RankNTypes #-}

{- |
Module      : Lockness.Ledgers.Archive.Scan
Description : Follow a network and keep the archive database
License     : Apache-2.0

Follows the chain over node-to-client chain sync and applies each
block to the archive database inside one transaction, together with
the engine's rollback log. Rollbacks go through the log; the change
stream and statistics files are cut back with them.
-}
module Lockness.Ledgers.Archive.Scan
    ( -- * Running a scan
      ScanConfig (..)
    , StartPoint (..)
    , ScanSummary (..)
    , runScan

      -- * The archive as a handle
    , ArchiveHandle (..)
    , withArchiveHandle
    , resumePoints
    , checkIntersection
    , validateScanConfig
    , checkFreeSpace
    , dueForSpaceCheck
    , reconcileStreams

      -- * Applying blocks
    , applyBlockFacts
    , followBlockFacts
    , undoInverse
    ) where

import Cardano.Chain.Slotting (EpochSlots (..))
import Cardano.Node.Client.BlockIndexer.Engine qualified as Engine
import Cardano.Node.Client.N2C.ChainSync
    ( Fetched (..)
    , HeaderPoint
    , mkChainSyncN2C
    , runChainSyncN2C
    )
import Cardano.Node.Client.Types (Block)
import ChainFollower
    ( Follower (..)
    , Intersector (..)
    , ProgressOrRewind (..)
    )
import ChainFollower.Backend (Following (..), Restoring (..))
import ChainFollower.Rollbacks.Store qualified as Rollbacks
import ChainFollower.Rollbacks.Types (RollbackPoint (..))
import ChainFollower.Runner qualified as Runner
import Control.Applicative ((<|>))
import Control.Concurrent.STM (newTVarIO)
import Control.Exception
    ( Exception
    , SomeException
    , fromException
    , throwIO
    , try
    )
import Control.Monad (forM, forM_, unless, void, when)
import Control.Monad.IO.Class (liftIO)
import Control.Tracer (nullTracer)
import Data.ByteString (ByteString)
import Data.ByteString.Short qualified as SBS
import Data.IORef
    ( IORef
    , modifyIORef'
    , newIORef
    , readIORef
    , writeIORef
    )
import Data.Maybe (isJust)
import Data.Set qualified as Set
import Data.Time.Clock (UTCTime, diffUTCTime, getCurrentTime)
import Data.Word (Word32, Word64)
import Database.KV.Cursor (Entry (..), lastEntry, prevEntry, seekKey)
import Database.KV.Transaction
    ( RunTransaction (..)
    , delete
    , insert
    , iterating
    , query
    )
import Lockness.Ledgers.Archive.Columns
    ( ArchiveTx
    , AssetTxKey (..)
    , BlockRow (..)
    , Cols (..)
    , FilteredTx (..)
    , Inverse (..)
    , TxLocation (..)
    , withArchive
    )
import Lockness.Ledgers.Archive.Extract (extractBlockFacts)
import Lockness.Ledgers.Archive.Stream
    ( Streams
    , appendBlock
    , changeStreamPath
    , closeStreams
    , liveOutputList
    , openStreams
    , truncateFiles
    , truncateStreams
    )
import Lockness.Ledgers.Archive.Types
import Ouroboros.Consensus.HardFork.Combinator.AcrossEras
    ( OneEraHash (..)
    )
import Ouroboros.Network.Block qualified as Network
import Ouroboros.Network.Magic (NetworkMagic (..))
import Ouroboros.Network.Point qualified as Network.Point
import System.Directory (doesDirectoryExist, doesFileExist)
import System.FilePath (takeDirectory, (</>))
import System.Process (readProcess)

-- | Where a scan of an empty database begins.
data StartPoint
    = FromOrigin
    | FromPoint BlockPoint
    deriving stock (Eq, Show)

-- | What a scan needs to know.
data ScanConfig = ScanConfig
    { scNetworkMagic :: Word32
    , scSocket :: FilePath
    -- ^ The node-to-client socket.
    , scDatabase :: FilePath
    , scOutputDir :: FilePath
    -- ^ Where the change stream and statistics files go.
    , scStart :: StartPoint
    , scFilters :: ArchiveFilters
    , scWindowStart :: Word64
    -- ^ Blocks from this slot on enter the change stream.
    , scByronEpochSlots :: Word64
    , scSecurityParam :: Int
    -- ^ Rollback points kept.
    , scStabilityWindow :: Word64
    -- ^ Blocks this many slots from the tip are followed with
    -- rollback support; earlier ones are restored without it.
    , scStopAtTip :: Bool
    , scDiskFloorBytes :: Integer
    -- ^ The scan stops when the free space of the database's volume falls below this.
    , scLog :: String -> IO ()
    }

-- | What a scan did.
data ScanSummary = ScanSummary
    { ssBlocks :: Word64
    , ssTransactions :: Word64
    , ssOutputsCreated :: Word64
    , ssFirst :: Maybe BlockPoint
    , ssLast :: Maybe BlockPoint
    , ssStarted :: UTCTime
    , ssFinished :: UTCTime
    , ssSeconds :: Double
    , ssReachedTip :: Bool
    , ssLiveOutputs :: Maybe Int
    -- ^ How many outputs the list of live outputs holds.
    }
    deriving stock (Show)

-- | A block with the block before it on the chain.
data Applied = Applied BlockFacts Predecessor SideLengths

-- | Raised to leave the chain-sync session when the tip is reached.
data ReachedTip = ReachedTip
    deriving stock (Show)

instance Exception ReachedTip

-- Applying a block -------------------------------------------------

{- | Apply a block to the columns and return what undoes it. Every
transaction is applied in order, so a transaction sees the outputs of
the ones before it in the same block.
-}
followBlockFacts
    :: ArchiveFilters
    -> BlockFacts
    -> Predecessor
    -> SideLengths
    -> ArchiveTx cf op Inverse
followBlockFacts filters facts predecessor sides = do
    let BlockPoint slot hash = bfPoint facts
    insert
        BlocksCol
        slot
        ( BlockRow
            hash
            predecessor
            (fromIntegral (length (bfTxs facts)))
            (Just sides)
        )
    inverses <- forM (bfTxs facts) (applyTx filters (bfPoint facts))
    pure (mempty{invBlocks = [slot]} <> mconcat inverses)

-- | 'followBlockFacts' without the inverse, for blocks restored far from the tip.
applyBlockFacts
    :: ArchiveFilters
    -> BlockFacts
    -> Predecessor
    -> SideLengths
    -> ArchiveTx cf op ()
applyBlockFacts filters facts predecessor =
    void . followBlockFacts filters facts predecessor

applyTx
    :: ArchiveFilters -> BlockPoint -> TxFact -> ArchiveTx cf op Inverse
applyTx filters (BlockPoint slot hash) tx = do
    let txId = tfId tx
        consumed = consumedInputs tx
        created = createdOutputs tx
        moved = Set.toList (assetsMoved tx)
        assetKeys =
            [ AssetTxKey (aiPolicy a) (aiName a) slot txId
            | a <- moved
            ]
    insert
        TxIndexCol
        txId
        (TxLocation slot hash (tfPosition tx) (tfValid tx))
    forM_ consumed $ \ref -> insert SpentByCol ref txId
    forM_ assetKeys $ \key -> insert AssetTxsCol key ()
    spentLive <-
        if Set.null (afAddresses filters)
            then pure []
            else
                concat
                    <$> forM
                        consumed
                        ( \ref ->
                            maybe [] (\address -> [(ref, address)])
                                <$> query LiveCol ref
                        )
    forM_ spentLive $ \(ref, _) -> delete LiveCol ref
    let liveCreated =
            [ (ofRef out, ofAddress out)
            | out <- created
            , ofAddress out `Set.member` afAddresses filters
            ]
    forM_ liveCreated $ uncurry (insert LiveCol)
    let keep =
            any ((`Set.member` afPolicies filters) . aiPolicy) moved
                || not (null liveCreated)
                || not (null spentLive)
    when keep $
        insert FilteredCol txId (FilteredTx (tfValid tx) (tfBytes tx))
    pure
        Inverse
            { invTxIndex = [txId]
            , invBlocks = []
            , invSpentBy = consumed
            , invAssetTxs = assetKeys
            , invFiltered = [txId | keep]
            , invLiveCreated = fst <$> liveCreated
            , invLiveSpent = spentLive
            }

{- | Undo one block: remove what it added and restore what it
displaced. Applied to the inverses of the blocks above a rollback
point, newest first.
-}
undoInverse :: Inverse -> ArchiveTx cf op ()
undoInverse inverse = do
    -- a block may create an output and spend it: restore first, then delete
    forM_ (invLiveSpent inverse) (uncurry (insert LiveCol))
    forM_ (invLiveCreated inverse) (delete LiveCol)
    forM_ (invFiltered inverse) (delete FilteredCol)
    forM_ (invAssetTxs inverse) (delete AssetTxsCol)
    forM_ (invSpentBy inverse) (delete SpentByCol)
    forM_ (invTxIndex inverse) (delete TxIndexCol)
    forM_ (invBlocks inverse) (delete BlocksCol)

-- Phases of the engine ------------------------------------------------

restoring
    :: ArchiveFilters
    -> Restoring IO (ArchiveTx cf op) Applied Inverse ByteString
restoring filters = phase
  where
    phase =
        Restoring
            { restore = \(Applied facts predecessor sides) -> do
                applyBlockFacts filters facts predecessor sides
                pure phase
            , toFollowing = pure (following filters)
            }

following
    :: ArchiveFilters
    -> Following IO (ArchiveTx cf op) Applied Inverse ByteString
following filters = phase
  where
    phase =
        Following
            { follow = \(Applied facts predecessor sides) -> do
                inverse <- followBlockFacts filters facts predecessor sides
                pure (inverse, Just (bpHash (bfPoint facts)), phase)
            , toRestoring = pure (restoring filters)
            , applyInverse = undoInverse
            }

type ArchiveEngine cf op =
    Engine.EngineState cf Cols op Applied Inverse ByteString

newEngine
    :: forall cf op
     . (forall a. ArchiveTx cf op a -> IO a)
    -> ArchiveFilters
    -> IO (ArchiveEngine cf op)
newEngine runTx filters = do
    newest <- runTx (iterating RollbackCol lastEntry)
    let followed = maybe False (isJust . rpMeta . entryValue) newest
    count <-
        if followed then runTx (Rollbacks.countPoints RollbackCol) else pure 0
    countVar <- newTVarIO count
    pure
        Engine.EngineState
            { Engine.engineRunTransaction = runTx
            , Engine.engineCount = countVar
            , Engine.enginePhase =
                if followed
                    then Runner.InFollowing count (following filters)
                    else Runner.InRestoration (restoring filters)
            }

-- | Undo the blocks above a slot. Blocks restored without inverses cannot be undone.
rollbackEngine
    :: Word64
    -> ArchiveEngine cf op
    -> IO (ArchiveEngine cf op)
rollbackEngine target engine =
    fst
        <$> Engine.rollbackEngineState
            RollbackCol
            ( \slot meta inverses -> do
                unless (isJust meta) $
                    liftIO . ioError . userError $
                        "cannot roll back to slot "
                            <> show target
                            <> ": block at slot "
                            <> show slot
                            <> " was applied without rollback support"
                mapM_ undoInverse (reverse inverses)
            )
            target
            engine

-- Resume points ---------------------------------------------------------

{- | The newest applied blocks, one after the other, newest first, as the
points to offer the node: as many as the rollback log can undo.
-}
resumePoints :: Int -> ArchiveTx cf op [BlockPoint]
resumePoints count = iterating BlocksCol (lastEntry >>= go count)
  where
    go 0 _ = pure []
    go _ Nothing = pure []
    go n (Just Entry{entryKey = slot, entryValue = row}) =
        (BlockPoint slot (brHash row) :) <$> (prevEntry >>= go (n - 1 :: Int))

-- The archive as one handle -------------------------------------------------

{- | The archive database with the engine over it: blocks go in, a
rollback takes them out, and the columns can be read.
-}
data ArchiveHandle = ArchiveHandle
    { ahApply :: Bool -> BlockFacts -> Predecessor -> SideLengths -> IO ()
    -- ^ Apply a block; the flag says it lies within the stability
    -- window of the tip, so it is applied with rollback support.
    , ahRollback :: Word64 -> IO ()
    -- ^ Undo every block above a slot.
    , ahRead :: forall a. (forall cf op. ArchiveTx cf op a) -> IO a
    -- ^ Read the columns in a transaction.
    }

{- | Open the database at a path and run an action with its handle.
@k@ is the number of rollback points kept.
-}
withArchiveHandle
    :: FilePath
    -> ArchiveFilters
    -> Int
    -> (ArchiveHandle -> IO a)
    -> IO a
withArchiveHandle path filters k action =
    withArchive path $ \runner -> do
        let runTx = runTransaction runner
        engine <- newEngine runTx filters
        ref <- newIORef engine
        action
            ArchiveHandle
                { ahApply = \within facts predecessor sides -> do
                    current <- readIORef ref
                    next <-
                        Engine.processEngineBlock
                            RollbackCol
                            k
                            within
                            (bpSlot (bfPoint facts))
                            (Applied facts predecessor sides)
                            current
                    writeIORef ref next
                , ahRollback = \target -> do
                    current <- readIORef ref
                    rollbackEngine target current >>= writeIORef ref
                , ahRead = \q -> runTx q
                }

-- Running -------------------------------------------------------------------

-- | The counters of a running scan.
data Counters = Counters
    { cBlocks :: !Word64
    , cTransactions :: !Word64
    , cOutputs :: !Word64
    , cFirst :: !(Maybe BlockPoint)
    , cLast :: !(Maybe BlockPoint)
    }

{- | Follow the network from the database's newest block, or from the
configured start point when the database is empty, and apply every
block. Returns when the tip is reached if the configuration says so,
and otherwise only when the connection ends.
-}
runScan :: ScanConfig -> IO ScanSummary
runScan cfg = do
    either (ioError . userError) pure (validateScanConfig cfg)
    checkFreeSpace (scDatabase cfg) (scDiskFloorBytes cfg)
    started <- getCurrentTime
    counters <- newIORef (Counters 0 0 0 Nothing Nothing)
    reached <- newIORef False
    withArchiveHandle
        (scDatabase cfg)
        (scFilters cfg)
        (scSecurityParam cfg)
        (\handle -> scanWith cfg handle counters reached)
    finished <- getCurrentTime
    Counters blocks txs outs first final <- readIORef counters
    reachedTip <- readIORef reached
    let streamPath = changeStreamPath (scOutputDir cfg)
    present <- doesFileExist streamPath
    live <-
        if present
            then
                Just
                    <$> liveOutputList
                        streamPath
                        (scOutputDir cfg </> "outputs-sample.txt")
            else pure Nothing
    pure
        ScanSummary
            { ssBlocks = blocks
            , ssTransactions = txs
            , ssOutputsCreated = outs
            , ssFirst = first
            , ssLast = final
            , ssStarted = started
            , ssFinished = finished
            , ssSeconds = realToFrac (diffUTCTime finished started)
            , ssReachedTip = reachedTip
            , ssLiveOutputs = live
            }

-- | What the callbacks of one chain-sync session share.
data Session = Session
    { seConfig :: ScanConfig
    , seHandle :: ArchiveHandle
    , seLast :: IORef Predecessor
    , seStreams :: Streams
    , seCounters :: IORef Counters
    , seProgress :: IORef (UTCTime, Word64)
    }

scanWith
    :: ScanConfig
    -> ArchiveHandle
    -> IORef Counters
    -> IORef Bool
    -> IO ()
scanWith cfg handle counters reached = do
    points <- ahRead handle (resumePoints (scSecurityParam cfg + 1))
    let populated = not (null points)
        offered
            | populated = headerPointOf <$> points
            | otherwise = [startHeaderPoint (scStart cfg)]
    reconcileStreams handle (scOutputDir cfg)
    lastRef <- newIORef AtOrigin
    now <- getCurrentTime
    progress <- newIORef (now, 0)
    streams <- openStreams (scOutputDir cfg) (scWindowStart cfg)
    let session =
            Session
                { seConfig = cfg
                , seHandle = handle
                , seLast = lastRef
                , seStreams = streams
                , seCounters = counters
                , seProgress = progress
                }
    result <-
        joinAttempt
            <$> try
                ( runChainSyncN2C
                    (EpochSlots (scByronEpochSlots cfg))
                    (NetworkMagic (scNetworkMagic cfg))
                    (scSocket cfg)
                    ( mkChainSyncN2C
                        nullTracer
                        nullTracer
                        (intersector session populated)
                        offered
                    )
                )
    closeStreams streams
    case result of
        Right () -> pure ()
        Left e -> case fromException e of
            Just ReachedTip -> writeIORef reached True
            Nothing -> throwIO e

intersector
    :: Session
    -> Bool
    -> Intersector HeaderPoint Network.SlotNo Fetched
intersector session populated =
    Intersector
        { intersectFound = \point -> do
            case point of
                Network.Point Network.Point.Origin
                    | populated ->
                        ioError . userError $
                            "chain-sync intersected at the origin over a \
                            \database that holds blocks"
                    | otherwise -> pure ()
                Network.Point (Network.Point.At p) -> do
                    let slot = Network.unSlotNo (Network.Point.blockPointSlot p)
                    checkIntersection (seHandle session) slot
                    rewind session slot
            writeIORef (seLast session) (predecessorOf point)
            pure (follower session)
        , intersectNotFound =
            ioError . userError $
                "chain-sync found no intersection with the points \
                \offered; the database holds a chain the node does not"
        }

-- | Undo what the database holds above a slot and cut the files back to it.
rewind :: Session -> Word64 -> IO ()
rewind session target = do
    ahRollback (seHandle session) target
    sides <- ahRead (seHandle session) committedSides >>= requireSides
    truncateStreams (seStreams session) sides

follower :: Session -> Follower HeaderPoint Network.SlotNo Fetched
follower session = self
  where
    cfg = seConfig session
    self =
        Follower
            { rollForward = \fetched tip -> do
                rollForwardBlock session (fetchedBlock fetched) tip
                pure self
            , rollBackward = \point -> do
                here <- readIORef (seLast session)
                case point of
                    Network.Point Network.Point.Origin
                        | here == AtOrigin -> pure ()
                        | otherwise -> ioError (userError "rollback to the origin")
                    Network.Point (Network.Point.At p) ->
                        rewind session (Network.unSlotNo (Network.Point.blockPointSlot p))
                writeIORef (seLast session) (predecessorOf point)
                scLog cfg ("rolled back to " <> show point)
                pure (Progress self)
            }

rollForwardBlock :: Session -> Block -> Network.SlotNo -> IO ()
rollForwardBlock session block tip = do
    let cfg = seConfig session
        facts = extractBlockFacts block
        point = bfPoint facts
        slot = bpSlot point
    predecessor <- readIORef (seLast session)
    writeIORef (seLast session) (After point)
    unless (bfIsBoundary facts) $ do
        applied <- cBlocks <$> readIORef (seCounters session)
        when (dueForSpaceCheck applied) $
            checkFreeSpace (scDatabase cfg) (scDiskFloorBytes cfg)
        sides <- appendBlock (seStreams session) facts
        ahApply
            (seHandle session)
            (withinWindow (scStabilityWindow cfg) slot (Network.unSlotNo tip))
            facts
            predecessor
            sides
        let created = length (concatMap createdOutputs (bfTxs facts))
        modifyIORef' (seCounters session) $ \c ->
            c
                { cBlocks = cBlocks c + 1
                , cTransactions = cTransactions c + fromIntegral (length (bfTxs facts))
                , cOutputs = cOutputs c + fromIntegral created
                , cFirst = cFirst c <|> Just point
                , cLast = Just point
                }
        reportProgress session point (Network.unSlotNo tip)
        when (scStopAtTip cfg && slot >= Network.unSlotNo tip) $
            throwIO ReachedTip

withinWindow :: Word64 -> Word64 -> Word64 -> Bool
withinWindow window slot tip = tip >= slot && tip - slot <= window

reportProgress :: Session -> BlockPoint -> Word64 -> IO ()
reportProgress session point tip = do
    c <- readIORef (seCounters session)
    (lastTime, lastBlocks) <- readIORef (seProgress session)
    when (cBlocks c - lastBlocks >= 20000) $ do
        now <- getCurrentTime
        let seconds = realToFrac (diffUTCTime now lastTime) :: Double
            rate = fromIntegral (cBlocks c - lastBlocks) / max 0.001 seconds
        writeIORef (seProgress session) (now, cBlocks c)
        scLog
            (seConfig session)
            ( "slot "
                <> show (bpSlot point)
                <> " of "
                <> show tip
                <> ", "
                <> show (cBlocks c)
                <> " blocks, "
                <> show (cTransactions c)
                <> " transactions, "
                <> show (round rate :: Int)
                <> " blocks/s"
            )

startHeaderPoint :: StartPoint -> HeaderPoint
startHeaderPoint FromOrigin = Network.Point Network.Point.Origin
startHeaderPoint (FromPoint p) = headerPointOf p

headerPointOf :: BlockPoint -> HeaderPoint
headerPointOf (BlockPoint slot hash) =
    Network.Point
        ( Network.Point.At
            ( Network.Point.Block
                (Network.SlotNo slot)
                (OneEraHash (SBS.toShort hash))
            )
        )

predecessorOf :: HeaderPoint -> Predecessor
predecessorOf (Network.Point Network.Point.Origin) = AtOrigin
predecessorOf
    (Network.Point (Network.Point.At (Network.Point.Block slot hash))) =
        After
            ( BlockPoint
                (Network.unSlotNo slot)
                (SBS.fromShort (getOneEraHash hash))
            )

-- | Free bytes of the volume holding a path.
freeBytes :: FilePath -> IO Integer
freeBytes path = do
    out <- readProcess "df" ["--output=avail", "-B1", path] ""
    case lines out of
        [_, value] | [(n, "")] <- reads value -> pure n
        _ -> ioError (userError ("cannot read the free space of " <> path))

-- | A session ends by returning or by raising; both are an outcome.
joinAttempt
    :: Either SomeException (Either SomeException ())
    -> Either SomeException ()
joinAttempt = either Left id

{- | Bring the files beside the database back to its newest committed
block. A block is written to the files before its transaction commits,
so a stop in between leaves a block there that the database never took.
-}
reconcileStreams :: ArchiveHandle -> FilePath -> IO ()
reconcileStreams handle dir = do
    sides <- ahRead handle committedSides >>= requireSides
    truncateFiles dir sides

{- | The sizes of the side files recorded with the newest committed block,
zero when there is none.
-}
committedSides :: ArchiveTx cf op (Maybe SideLengths)
committedSides = do
    newest <- iterating BlocksCol lastEntry
    pure (maybe (Just (SideLengths 0 0)) (brSides . entryValue) newest)

{- | Refuse an intersection the rollback log cannot serve: every block
above the point needs its stored inverse.
-}
checkIntersection :: ArchiveHandle -> Word64 -> IO ()
checkIntersection handle target = do
    gap <- ahRead handle $ do
        above <- iterating BlocksCol (seekKey (target + 1))
        case above of
            Nothing -> pure Nothing
            Just Entry{entryKey = slot} -> do
                row <- query RollbackCol slot
                pure $ case row of
                    Just RollbackPoint{rpMeta = Just _} -> Nothing
                    _ -> Just slot
    forM_ gap $ \slot ->
        ioError . userError $
            "intersection at slot "
                <> show target
                <> " is below the rollback coverage: the block at slot "
                <> show slot
                <> " has no stored inverse"

-- | Refuse a configuration the scan cannot honour.
validateScanConfig :: ScanConfig -> Either String ()
validateScanConfig cfg
    | not (Set.null (afAddresses (scFilters cfg)))
        && scStart cfg /= FromOrigin =
        Left
            "address filters need a scan from the origin: an output created at a selected address before the start point is not tracked, so the transactions that spend it would be missed"
    | otherwise = Right ()

-- | Refuse when the volume of a path has less free space than a floor.
checkFreeSpace :: FilePath -> Integer -> IO ()
checkFreeSpace path wanted = do
    free <- freeBytes =<< nearestExisting path
    when (free < wanted) $
        ioError . userError $
            "the free space of the volume of "
                <> path
                <> " is "
                <> show free
                <> " bytes, below the floor of "
                <> show wanted

-- | Whether the free space is checked before the block with this number.
dueForSpaceCheck :: Word64 -> Bool
dueForSpaceCheck n = n `mod` 256 == 0

-- | The longest prefix of a path that exists, for questions about its volume.
nearestExisting :: FilePath -> IO FilePath
nearestExisting path = do
    exists <- doesDirectoryExist path
    if exists || parent == path then pure path else nearestExisting parent
  where
    parent = takeDirectory path

{- | A database written before the sizes of the side files were recorded
cannot say where to cut them, so it is not resumed.
-}
requireSides :: Maybe SideLengths -> IO SideLengths
requireSides = maybe refuse pure
  where
    refuse =
        ioError . userError $
            "the newest block was written before the sizes of the side files were recorded; \
            \this database can be read but not resumed"
