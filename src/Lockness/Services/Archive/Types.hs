{- |
Module      : Lockness.Services.Archive.Types
Description : Identifiers and block facts shared by the scanner
License     : Apache-2.0

The vocabulary the archive database and the block extraction share:
transaction identifiers, output references, block points, and the
facts one block carries (its transactions, the outputs they create and
the outputs they consume).
-}
module Lockness.Services.Archive.Types
    ( -- * Identifiers
      TxId (..)
    , OutputRef (..)
    , AssetId (..)
    , BlockPoint (..)
    , Predecessor (..)
    , SideLengths (..)

      -- * Block facts
    , BlockFacts (..)
    , TxFact (..)
    , OutputFact (..)
    , createdOutputs
    , consumedInputs
    , assetsMoved

      -- * Filters
    , ArchiveFilters (..)
    , noFilters
    ) where

import Data.ByteString (ByteString)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Word (Word32, Word64)

-- | A transaction identifier: 32 bytes, the hash of the body.
newtype TxId = TxId {unTxId :: ByteString}
    deriving stock (Eq, Ord, Show)

-- | A transaction output: its transaction and its position.
data OutputRef = OutputRef
    { orTx :: TxId
    , orIndex :: Word32
    }
    deriving stock (Eq, Ord, Show)

-- | A native asset: policy identifier (28 bytes) and asset name.
data AssetId = AssetId
    { aiPolicy :: ByteString
    , aiName :: ByteString
    }
    deriving stock (Eq, Ord, Show)

-- | A block of the chain: its slot and its header hash.
data BlockPoint = BlockPoint
    { bpSlot :: Word64
    , bpHash :: ByteString
    }
    deriving stock (Eq, Ord, Show)

-- | The block before another on the chain.
data Predecessor
    = -- | The first block of the chain.
      AtOrigin
    | -- | The block it follows.
      After BlockPoint
    deriving stock (Eq, Show)

{- | The sizes in bytes of the two files beside the database after a
block: the change stream and the statistics.
-}
data SideLengths = SideLengths
    { slChange :: Word64
    , slStats :: Word64
    }
    deriving stock (Eq, Show)

{- | One output of a transaction, as the scanner keeps it: where it is,
the address it pays (raw address bytes), the size in bytes of its
encoding, and the assets it carries.
-}
data OutputFact = OutputFact
    { ofRef :: OutputRef
    , ofAddress :: ByteString
    , ofSize :: Word32
    , ofAssets :: [AssetId]
    }
    deriving stock (Eq, Show)

{- | What one transaction of a block says.

A transaction whose scripts failed validation consumes its collateral
inputs and creates only its collateral return output; its ordinary
inputs, outputs and mint field never took effect.
-}
data TxFact = TxFact
    { tfId :: TxId
    , tfPosition :: Word32
    -- ^ Index of the transaction in its block.
    , tfValid :: Bool
    , tfInputs :: [OutputRef]
    -- ^ Inputs of the body (not reference inputs).
    , tfCollateralInputs :: [OutputRef]
    , tfOutputs :: [OutputFact]
    , tfCollateralReturn :: Maybe OutputFact
    , tfMint :: [AssetId]
    -- ^ Assets named by the mint field, minted or burned.
    , tfBurned :: [AssetId]
    -- ^ Those of them whose quantity in the mint field is negative.
    , tfBytes :: ByteString
    -- ^ The transaction as the block carries it.
    }
    deriving stock (Eq, Show)

-- | What one block says.
data BlockFacts = BlockFacts
    { bfPoint :: BlockPoint
    , bfIsBoundary :: Bool
    -- ^ A Byron epoch boundary block: it carries no transactions.
    , bfTxs :: [TxFact]
    }
    deriving stock (Eq, Show)

-- | The outputs a transaction creates.
createdOutputs :: TxFact -> [OutputFact]
createdOutputs tx
    | tfValid tx = tfOutputs tx
    | otherwise = maybe [] pure (tfCollateralReturn tx)

-- | The outputs a transaction consumes.
consumedInputs :: TxFact -> [OutputRef]
consumedInputs tx
    | tfValid tx = tfInputs tx
    | otherwise = tfCollateralInputs tx

{- | The assets a transaction moves: those of the outputs it creates,
and, for a valid transaction, those of its mint field.
-}
assetsMoved :: TxFact -> Set AssetId
assetsMoved tx =
    Set.fromList $
        concatMap ofAssets (createdOutputs tx)
            <> (if tfValid tx then tfMint tx else [])

{- | What the filtered copy keeps: transactions whose outputs, or mint
field when valid, carry one of the policies.
-}
newtype ArchiveFilters = ArchiveFilters
    { afPolicies :: Set ByteString
    }
    deriving stock (Eq, Show)

-- | Filters that keep nothing.
noFilters :: ArchiveFilters
noFilters = ArchiveFilters Set.empty
