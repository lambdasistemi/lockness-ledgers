{- |
Module      : Main
Description : The provider's follower against a devnet node
License     : Apache-2.0

Starts a cardano-node from the devnet genesis of the cardano-node-clients
devnet library and runs the provider's follower against its socket. The
genesis directory comes from the environment variable E2E_GENESIS_DIR
and the node program from the PATH, as in that library.
-}
module Main (main) where

import Cardano.Chain.Slotting (EpochSlots (..))
import Cardano.Node.Client.E2E.Devnet (withCardanoNode)
import Cardano.Node.Client.E2E.Setup (devnetMagic, genesisDir)
import Cardano.Node.Client.N2C.Connection
    ( newLSQChannel
    , newLTxSChannel
    , runNodeClient
    )
import Cardano.Node.Client.N2C.LocalStateQuery
    ( queryAcquiredLSQ
    , withAcquiredLSQ
    )
import Cardano.Node.Client.Types (Block)
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Monad ((>=>))
import Data.ByteString.Short qualified as SBS
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Word (Word64)
import Lockness.Services.Archive.Types (BlockPoint (..))
import Lockness.Services.Provider.Follower
    ( FollowerConfig (..)
    , withFollower
    )
import Ouroboros.Consensus.HardFork.Combinator.AcrossEras
    ( getOneEraHash
    )
import Ouroboros.Consensus.Ledger.Query
    ( Query (GetChainBlockNo, GetChainPoint)
    )
import Ouroboros.Network.Block qualified as Network
import Ouroboros.Network.Point (WithOrigin (..))
import Ouroboros.Network.Point qualified as Point
import System.Timeout (timeout)
import Test.Hspec
    ( aroundAll
    , describe
    , hspec
    , it
    , shouldSatisfy
    )

-- | The tip of the node: its point and its block number.
data Tip = Tip
    { tipPoint :: BlockPoint
    , tipBlockNumber :: Word64
    }
    deriving stock (Eq, Show)

main :: IO ()
main =
    hspec $
        aroundAll withDevnetSocket $
            describe "The devnet" $
                do
                    it "starts a node from the genesis of the devnet library" $
                        queryTip >=> (`shouldSatisfy` (/= Nothing))
                    it
                        "has the follower apply blocks until its last point is the \
                        \node's tip, above block zero, and keep up with it"
                        $ \socket -> withFollower (config socket) $ \lastApplied -> do
                            seen <- newIORef (Nothing, Nothing)
                            let reach minimum' =
                                    timeout
                                        (60 * seconds)
                                        (untilTip socket lastApplied seen minimum')
                                        >>= maybe (failure seen) pure
                            first <- reach warmUpBlocks
                            -- a follower that stopped applying after some
                            -- blocks has matched the tip once; it cannot match
                            -- it again after the node has moved on
                            _ <- reach (first + keepUpBlocks)
                            pure ()

{- | The follower must match a tip that is already this many blocks long,
ten seconds of devnet, and then match it again after the node has added
the second number of blocks.
-}
warmUpBlocks, keepUpBlocks :: Word64
warmUpBlocks = 100
keepUpBlocks = 20

failure :: IORef (Maybe BlockPoint, Maybe Tip) -> IO a
failure seen = do
    observed <- readIORef seen
    ioError $
        userError $
            "within a minute the follower's last applied point never equalled \
            \the node's tip; last seen (follower, node): "
                <> show observed

seconds :: Int
seconds = 1000000

-- | Run a test against the socket of a node started from the devnet genesis.
withDevnetSocket :: (FilePath -> IO ()) -> IO ()
withDevnetSocket action = do
    genesis <- genesisDir
    withCardanoNode genesis $ \socket _startTime -> action socket

config :: FilePath -> FollowerConfig
config socket =
    FollowerConfig
        { fcSocket = socket
        , fcNetworkMagic = devnetMagic
        , fcByronEpochSlots = EpochSlots 42
        }

{- | Query the node's tip over local state query, a protocol the follower
does not use. Nothing at the origin.
-}
queryTip :: FilePath -> IO (Maybe Tip)
queryTip socket = do
    lsq <- newLSQChannel 16
    ltxs <- newLTxSChannel 16
    withAsync (runNodeClient devnetMagic socket lsq ltxs) $ \_ ->
        withAcquiredLSQ lsq $ \acquired -> do
            point <-
                queryAcquiredLSQ
                    acquired
                    (GetChainPoint :: Query Block (Network.Point Block))
            number <- queryAcquiredLSQ acquired GetChainBlockNo
            pure $ case (point, number) of
                (Network.Point (At (Point.Block slot hash)), At blockNumber) ->
                    Just
                        Tip
                            { tipPoint =
                                BlockPoint
                                    (Network.unSlotNo slot)
                                    (SBS.fromShort (getOneEraHash hash))
                            , tipBlockNumber = Network.unBlockNo blockNumber
                            }
                _ -> Nothing

{- | The node keeps producing blocks, a block every tenth of a second, so
the node's tip is read between two reads of the follower's last point,
repeatedly, until the tip is the follower's last point and its block
number is at least the given one. Returns that block number. The last
reads are kept for the failure message.
-}
untilTip
    :: FilePath
    -> IO (Maybe BlockPoint)
    -> IORef (Maybe BlockPoint, Maybe Tip)
    -> Word64
    -> IO Word64
untilTip socket lastApplied seen minimumBlock = go
  where
    go = do
        before <- lastApplied
        tip <- queryTip socket
        after <- lastApplied
        writeIORef seen (after, tip)
        case tip of
            Just t
                | tipBlockNumber t >= minimumBlock
                , Just (tipPoint t) `elem` [before, after] ->
                    pure (tipBlockNumber t)
            _ -> threadDelay 20000 >> go
