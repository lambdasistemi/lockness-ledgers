{- |
Module      : Lockness.Services.Provider.Follower
Description : Follows a node over node-to-client chain sync
License     : Apache-2.0

Follows the chain of a node from its origin over node-to-client chain
sync and reports the last block applied.
-}
module Lockness.Services.Provider.Follower
    ( FollowerConfig (..)
    , withFollower
    ) where

import Cardano.Chain.Slotting (EpochSlots)
import Cardano.Node.Client.N2C.ChainSync
    ( Fetched (..)
    , HeaderPoint
    , mkChainSyncN2C
    , runChainSyncN2C
    )
import ChainFollower
    ( Follower (..)
    , Intersector (..)
    , ProgressOrRewind (..)
    )
import Control.Concurrent.Async (link, withAsync)
import Control.Exception (throwIO)
import Control.Tracer (nullTracer)
import Data.ByteString.Short qualified as SBS
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Lockness.Services.Archive.Node (blockPointOf)
import Lockness.Services.Archive.Types (BlockPoint (..))
import Ouroboros.Consensus.HardFork.Combinator.AcrossEras
    ( OneEraHash (..)
    )
import Ouroboros.Network.Block qualified as Network
import Ouroboros.Network.Magic (NetworkMagic)
import Ouroboros.Network.Point qualified as Point

-- | Where the node is and how its chain is read.
data FollowerConfig = FollowerConfig
    { fcSocket :: FilePath
    -- ^ the node's local socket
    , fcNetworkMagic :: NetworkMagic
    -- ^ the network magic of the node
    , fcByronEpochSlots :: EpochSlots
    -- ^ the number of slots of a Byron epoch
    }

{- | Follow the node while the action runs. The action receives a
reader of the last block applied: nothing until the first block is
applied, and the point the chain was rolled back to after a rollback.

If the connection to the node fails or ends, the exception is raised
in the thread running the action.
-}
withFollower
    :: FollowerConfig
    -> (IO (Maybe BlockPoint) -> IO a)
    -> IO a
withFollower config action = do
    applied <- newIORef Nothing
    withAsync (follow config applied) $ \thread -> do
        link thread
        action (readIORef applied)

-- | Follow from the origin until the connection ends.
follow :: FollowerConfig -> IORef (Maybe BlockPoint) -> IO ()
follow config applied = do
    result <-
        runChainSyncN2C
            (fcByronEpochSlots config)
            (fcNetworkMagic config)
            (fcSocket config)
            ( mkChainSyncN2C
                nullTracer
                nullTracer
                (intersector applied)
                [Network.Point Point.Origin]
            )
    either throwIO (const (ioError (userError "chain sync ended"))) result

intersector
    :: IORef (Maybe BlockPoint)
    -> Intersector HeaderPoint Network.SlotNo Fetched
intersector applied =
    Intersector
        { intersectFound = \_ -> pure (follower applied)
        , intersectNotFound =
            ioError (userError "chain sync found no intersection")
        }

follower
    :: IORef (Maybe BlockPoint)
    -> Follower HeaderPoint Network.SlotNo Fetched
follower applied = self
  where
    self =
        Follower
            { rollForward = \fetched _tip -> do
                writeIORef applied (Just (blockPointOf (fetchedBlock fetched)))
                pure self
            , rollBackward = \point -> do
                writeIORef applied (pointOf point)
                pure (Progress self)
            }

pointOf :: HeaderPoint -> Maybe BlockPoint
pointOf (Network.Point Point.Origin) = Nothing
pointOf (Network.Point (Point.At (Point.Block slot hash))) =
    Just
        ( BlockPoint
            (Network.unSlotNo slot)
            (SBS.fromShort (getOneEraHash hash))
        )
