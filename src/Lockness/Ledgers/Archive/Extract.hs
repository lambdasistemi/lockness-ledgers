{- |
Module      : Lockness.Ledgers.Archive.Extract
Description : One consensus block to the facts it carries
License     : Apache-2.0
-}
module Lockness.Ledgers.Archive.Extract
    ( extractBlockFacts
    ) where

import Cardano.Node.Client.Types (Block)
import Lockness.Ledgers.Archive.Node (blockPointOf)
import Lockness.Ledgers.Archive.Types (BlockFacts (..))

-- | Everything the scanner keeps from one block.
extractBlockFacts :: Block -> BlockFacts
extractBlockFacts block =
    BlockFacts
        { bfPoint = blockPointOf block
        , bfIsBoundary = False
        , bfTxs = []
        }
