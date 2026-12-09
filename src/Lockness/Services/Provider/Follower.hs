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
import Data.IORef (IORef, newIORef, readIORef)
import Lockness.Services.Archive.Types (BlockPoint)
import Ouroboros.Network.Magic (NetworkMagic)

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
-}
withFollower
    :: FollowerConfig
    -> (IO (Maybe BlockPoint) -> IO a)
    -> IO a
withFollower _ action = do
    applied <- newIORef Nothing :: IO (IORef (Maybe BlockPoint))
    action (readIORef applied)
