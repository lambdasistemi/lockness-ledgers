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
    , freeBytesOf
    , scanBlocks
    , ScanRecord (..)
    , recordOf
    , checkScanRecord
    , keepRecord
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
    , finally
    , fromException
    , throwIO
    , try
    )
import Control.Monad (forM, forM_, replicateM, unless, void, when)
import Control.Monad.IO.Class (liftIO)
import Control.Tracer (nullTracer)
import Data.Binary.Get
    ( getByteString
    , getWord32be
    , getWord64be
    , getWord8
    , runGetOrFail
    )
import Data.Binary.Put
    ( putByteString
    , putWord32be
    , putWord64be
    , putWord8
    , runPut
    )
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Short qualified as SBS
import Data.IORef
    ( IORef
    , modifyIORef'
    , newIORef
    , readIORef
    , writeIORef
    )
import Data.List (intercalate)
import Data.Maybe (isJust, isNothing)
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
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..))
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Ptr (Ptr)
import Foreign.Storable (peekByteOff)
import Lockness.Ledgers.Archive.Columns
    ( ArchiveTx
    , AssetTxKey (..)
    , BlockRow (..)
    , Cols (..)
    , FilteredTx (..)
    , Inverse (..)
    , Meta (..)
    , TxLocation (..)
    , withArchiveMeta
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
    , scFreeBytes :: FilePath -> IO Integer
    -- ^ The free bytes of the volume of a path that exists; 'freeBytesOf' in a real scan.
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
    , ahMeta :: Meta
    -- ^ The named values kept beside the columns.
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
    withArchiveMeta path $ \runner meta -> do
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
                , ahMeta = meta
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
runScan cfg = scanThrough cfg $ \session offered populated -> do
    reached <- newIORef False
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
    case result of
        Right () -> pure False
        Left e -> case fromException e of
            Just ReachedTip -> writeIORef reached True >> readIORef reached
            Nothing -> throwIO e

{- | A scan over blocks given in order, each with the slot of the tip at
the time, as the follower would apply them: the same checks, the same
files, the same end. The blocks follow the database's newest block.
-}
scanBlocks :: ScanConfig -> [(Block, Word64)] -> IO ScanSummary
scanBlocks cfg blocks = scanThrough cfg $ \session _ _ -> do
    outcome <-
        try $
            forM_ blocks $ \(block, tip) ->
                rollForwardBlock session block (Network.SlotNo tip)
    case outcome of
        Right () -> pure False
        Left ReachedTip -> pure True

{- | What every scan does around its source of blocks: validate and check
the free space before anything is written, check the configuration
against the database's record, bring the side files back to the
committed state, run the source, check the free space once more and only
then write the list of live outputs and report.
-}
scanThrough
    :: ScanConfig
    -> (Session -> [HeaderPoint] -> Bool -> IO Bool)
    -> IO ScanSummary
scanThrough cfg source = do
    either (ioError . userError) pure (validateScanConfig cfg)
    checkFreeSpace cfg
    started <- getCurrentTime
    counters <- newIORef (Counters 0 0 0 Nothing Nothing)
    reachedTip <-
        withArchiveHandle
            (scDatabase cfg)
            (scFilters cfg)
            (scSecurityParam cfg)
            $ \handle -> do
                points <- ahRead handle (resumePoints (scSecurityParam cfg + 1))
                let populated = not (null points)
                    offered
                        | populated = headerPointOf <$> points
                        | otherwise = [startHeaderPoint (scStart cfg)]
                keepRecord handle populated cfg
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
                source session offered populated `finally` closeStreams streams
    checkFreeSpace cfg
    finished <- getCurrentTime
    Counters blocks txs outs first final <- readIORef counters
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
        sides <- appendBlock (seStreams session) facts
        ahApply
            (seHandle session)
            (withinWindow (scStabilityWindow cfg) slot (Network.unSlotNo tip))
            facts
            predecessor
            sides
        checkFreeSpace cfg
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

-- | Refuse when the volume of the database has less free space than the floor.
checkFreeSpace :: ScanConfig -> IO ()
checkFreeSpace cfg = do
    free <- scFreeBytes cfg =<< nearestExisting (scDatabase cfg)
    when (free < scDiskFloorBytes cfg) $
        ioError . userError $
            "the free space of the volume of "
                <> scDatabase cfg
                <> " is "
                <> show free
                <> " bytes, below the floor of "
                <> show (scDiskFloorBytes cfg)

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

{- | What a database remembers of the scan that created it, so that a
later run cannot silently change what the database holds: where the
scan began, what it selected, where the change stream began.
-}
data ScanRecord = ScanRecord
    { srStart :: StartPoint
    , srPolicies :: [ByteString]
    , srAddresses :: [ByteString]
    , srWindowStart :: Word64
    }
    deriving stock (Eq, Show)

-- | The record of a configuration.
recordOf :: ScanConfig -> ScanRecord
recordOf cfg =
    ScanRecord
        (scStart cfg)
        (Set.toAscList (afPolicies (scFilters cfg)))
        (Set.toAscList (afAddresses (scFilters cfg)))
        (scWindowStart cfg)

recordKey :: ByteString
recordKey = "lockness.scan-configuration"

encodeRecord :: ScanRecord -> ByteString
encodeRecord (ScanRecord start policies addresses window) =
    BL.toStrict . runPut $ do
        case start of
            FromOrigin -> putWord8 0
            FromPoint (BlockPoint slot hash) ->
                putWord8 1 >> putWord64be slot >> putBlob hash
        putList policies
        putList addresses
        putWord64be window
  where
    putBlob b = putWord32be (fromIntegral (BS.length b)) >> putByteString b
    putList xs = putWord32be (fromIntegral (length xs)) >> mapM_ putBlob xs

decodeRecord :: ByteString -> Maybe ScanRecord
decodeRecord bytes =
    case runGetOrFail get (BL.fromStrict bytes) of
        Right (rest, _, record) | BL.null rest -> Just record
        _ -> Nothing
  where
    get = do
        tag <- getWord8
        start <- case tag of
            0 -> pure FromOrigin
            1 -> FromPoint <$> (BlockPoint <$> getWord64be <*> getBlob)
            _ -> fail "a start tag is 0 or 1"
        ScanRecord start <$> getList <*> getList <*> getWord64be
    getBlob = getWord32be >>= getByteString . fromIntegral
    getList = getWord32be >>= \n -> replicateM (fromIntegral n) getBlob

{- | Whether a scan with a configuration may go on over a database. The
database that has no record is taken as one created by a scan from the
origin without address filters, which is what the first builds did.
-}
checkScanRecord
    :: Maybe ScanRecord -> Bool -> ScanRecord -> Either String ()
checkScanRecord Nothing populated current
    | populated
        && (srStart current /= FromOrigin || not (null (srAddresses current))) =
        Left
            "this database has no record of its scan configuration and is taken as created from the origin without address filters; this run starts elsewhere or selects addresses"
    | otherwise = Right ()
checkScanRecord (Just stored) _ current =
    case [ name
         | (name, differs) <-
            [ ("start point", srStart stored /= srStart current)
            , ("policies", srPolicies stored /= srPolicies current)
            , ("addresses", srAddresses stored /= srAddresses current)
            ,
                ( "change stream window start"
                , srWindowStart stored /= srWindowStart current
                )
            ]
         , differs
         ] of
        [] -> Right ()
        names ->
            Left $
                "this database was created by a scan with another configuration; these differ: "
                    <> intercalate ", " names

{- | Check the configuration against the database's record, and keep it
as the record when the database has none.
-}
keepRecord :: ArchiveHandle -> Bool -> ScanConfig -> IO ()
keepRecord handle populated cfg = do
    stored <- metaGet (ahMeta handle) recordKey
    record <- case stored of
        Nothing -> pure Nothing
        Just bytes ->
            maybe
                (ioError (userError "the scan record of the database cannot be read"))
                (pure . Just)
                (decodeRecord bytes)
    either
        (ioError . userError)
        pure
        (checkScanRecord record populated (recordOf cfg))
    when (isNothing record) $
        metaPut (ahMeta handle) recordKey (encodeRecord (recordOf cfg))

{- | The free bytes of the volume of a path, from @statvfs@ (the layout of
the structure is that of Linux on x86-64).
-}
freeBytesOf :: FilePath -> IO Integer
freeBytesOf path =
    withCString path $ \cPath ->
        allocaBytes 256 $ \buffer -> do
            status <- c_statvfs cPath buffer
            when (status /= 0) $
                ioError (userError ("cannot read the free space of " <> path))
            fragment <- peekByteOff buffer 8 :: IO Word64
            available <- peekByteOff buffer 32 :: IO Word64
            pure (toInteger fragment * toInteger available)

foreign import ccall unsafe "statvfs"
    c_statvfs :: CString -> Ptr () -> IO CInt
