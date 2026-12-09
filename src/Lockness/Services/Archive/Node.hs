{-# LANGUAGE RankNTypes #-}

{- |
Module      : Lockness.Services.Archive.Node
Description : Reading one block from the node over node-to-client chain sync
License     : Apache-2.0

The node serves no block by identifier over node-to-client. A block is
read by asking chain sync to intersect at the block before it and
taking the next block it sends. The only way in is the node's local
socket.
-}
module Lockness.Services.Archive.Node
    ( NodeConnection (..)
    , NodeRefusal (..)
    , nodeAtSocket
    , blockPointOf
    , encodeBlock
    , decodeBlock
    ) where

import Cardano.Chain.Slotting (EpochSlots (..))
import Cardano.Node.Client.N2C.ChainSync
    ( Fetched (..)
    , HeaderPoint
    , mkChainSyncN2C
    , runChainSyncN2C
    )
import Cardano.Node.Client.N2C.Codecs (mkCcfg, n2cVersion)
import Cardano.Node.Client.Types (Block)
import ChainFollower
    ( Follower (..)
    , Intersector (..)
    , ProgressOrRewind (..)
    )
import Codec.CBOR.Read (deserialiseFromBytes)
import Codec.CBOR.Write (toLazyByteString)
import Control.Exception
    ( Exception
    , SomeException
    , fromException
    , throwIO
    , try
    )
import Control.Tracer (nullTracer)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Short qualified as SBS
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Word (Word32, Word64)
import Lockness.Services.Archive.Types
    ( BlockPoint (..)
    , Predecessor (..)
    )
import Ouroboros.Consensus.HardFork.Combinator.AcrossEras
    ( OneEraHash (..)
    )
import Ouroboros.Consensus.Node.Serialisation
    ( decodeNodeToClient
    , encodeNodeToClient
    )
import Ouroboros.Network.Block qualified as Network
import Ouroboros.Network.Magic (NetworkMagic (..))
import Ouroboros.Network.Point qualified as Network.Point

-- | Why the node did not give the block asked for.
data NodeRefusal
    = -- | The node's chain does not contain the block before it.
      PredecessorUnknown Predecessor
    | -- | The node's chain ends at the block before it.
      NoBlockAfter Predecessor
    deriving stock (Eq, Show)

-- | A way to read the block that follows a given block.
newtype NodeConnection = NodeConnection
    { readBlockAfter :: Predecessor -> IO (Either NodeRefusal Block)
    }

data Stop
    = GotBlock
    | NotFound
    deriving stock (Show)

instance Exception Stop

{- | A connection through the node's local socket; each read opens a
chain-sync session, so its cost includes the connection.
-}
nodeAtSocket :: Word32 -> Word64 -> FilePath -> NodeConnection
nodeAtSocket magic byronEpochSlots socket =
    NodeConnection $ \predecessor -> do
        found <- newIORef Nothing
        let intersector =
                Intersector
                    { intersectFound = \_ -> pure (follower found)
                    , intersectNotFound = throwIO NotFound
                    }
            follower sink =
                Follower
                    { rollForward = \fetched _ -> do
                        writeIORef sink (Just (fetchedBlock fetched))
                        throwIO GotBlock
                    , rollBackward = \_ -> pure (Progress (follower sink))
                    }
        result <-
            joinAttempt
                <$> try
                    ( runChainSyncN2C
                        (EpochSlots byronEpochSlots)
                        (NetworkMagic magic)
                        socket
                        ( mkChainSyncN2C
                            nullTracer
                            nullTracer
                            intersector
                            [headerPoint predecessor]
                        )
                    )
        block <- readIORef found
        case (result, block) of
            (_, Just b) -> pure (Right b)
            (Left e, Nothing) -> case fromException e of
                Just NotFound -> pure (Left (PredecessorUnknown predecessor))
                _ -> throwIO (e :: SomeException)
            (Right (), Nothing) -> pure (Left (NoBlockAfter predecessor))

headerPoint :: Predecessor -> HeaderPoint
headerPoint AtOrigin = Network.Point Network.Point.Origin
headerPoint (After (BlockPoint slot hash)) =
    Network.Point
        ( Network.Point.At
            ( Network.Point.Block
                (Network.SlotNo slot)
                (OneEraHash (SBS.toShort hash))
            )
        )

-- | A block as the node sends it over node-to-client.
encodeBlock :: Word64 -> Block -> ByteString
encodeBlock byronEpochSlots =
    BL.toStrict
        . toLazyByteString
        . encodeNodeToClient @Block
            (mkCcfg (EpochSlots byronEpochSlots))
            n2cVersion

-- | Read a block back from 'encodeBlock'.
decodeBlock :: Word64 -> ByteString -> Either String Block
decodeBlock byronEpochSlots bytes =
    case deserialiseFromBytes
        ( decodeNodeToClient @Block
            (mkCcfg (EpochSlots byronEpochSlots))
            n2cVersion
        )
        (BL.fromStrict bytes) of
        Left err -> Left (show err)
        Right (rest, block)
            | BL.null rest -> Right block
            | otherwise -> Left "bytes remain after the block"

-- | A session ends by returning or by raising; both are an outcome.
joinAttempt
    :: Either SomeException (Either SomeException ())
    -> Either SomeException ()
joinAttempt = either Left id

-- | The slot and the header hash of a block.
blockPointOf :: Block -> BlockPoint
blockPointOf block =
    case Network.blockPoint block of
        Network.Point Network.Point.Origin -> BlockPoint 0 mempty
        Network.Point (Network.Point.At (Network.Point.Block slot hash)) ->
            BlockPoint
                (Network.unSlotNo slot)
                (SBS.fromShort (getOneEraHash hash))
