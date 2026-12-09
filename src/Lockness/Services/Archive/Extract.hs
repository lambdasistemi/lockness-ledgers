{-# LANGUAGE DataKinds #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE TypeFamilies #-}

{- |
Module      : Lockness.Services.Archive.Extract
Description : One consensus block to the facts it carries
License     : Apache-2.0

A pure reading of a block, Byron to Conway: its point, whether it is a
Byron epoch boundary block, and for each transaction its identifier,
position, validity, inputs, collateral, outputs (with address, encoded
size and assets), mint field and the bytes the block carries.
-}
module Lockness.Services.Archive.Extract
    ( extractBlockFacts
    ) where

import Cardano.Chain.Block (ABlockOrBoundary (..), blockAnnotation)
import Cardano.Chain.UTxO qualified as ByronUTxO
import Cardano.Crypto.Hash (Blake2b_256, Hash, hashToBytes, hashWith)
import Cardano.Crypto.Hashing (abstractHashToBytes)
import Cardano.Ledger.Address
    ( Addr (..)
    , BootstrapAddress (..)
    , serialiseAddr
    )
import Cardano.Ledger.Allegra ()
import Cardano.Ledger.Alonzo.Tx
    ( AlonzoEraTx
    , IsValid (..)
    , isValidTxL
    )
import Cardano.Ledger.Alonzo.TxBody (collateralInputsTxBodyL)
import Cardano.Ledger.Babbage.TxBody
    ( BabbageEraTxBody
    , collateralReturnTxBodyL
    )
import Cardano.Ledger.BaseTypes (TxIx (..), strictMaybeToMaybe)
import Cardano.Ledger.Binary (serialize')
import Cardano.Ledger.Core
    ( EraTx
    , EraTxOut
    , TopTx
    , addrTxOutL
    , bodyTxL
    , eraProtVerLow
    , inputsTxBodyL
    , outputsTxBodyL
    , txIdTxBody
    , valueTxOutL
    )
import Cardano.Ledger.Core qualified as Ledger
import Cardano.Ledger.Hashes (ScriptHash (..), extractHash)
import Cardano.Ledger.Mary.Core (MaryEraTxBody, mintTxBodyL)
import Cardano.Ledger.Mary.Value
    ( AssetName (..)
    , MaryValue (..)
    , MultiAsset
    , PolicyID (..)
    , flattenMultiAsset
    )
import Cardano.Ledger.TxIn qualified as TxIn
import Cardano.Node.Client.Types (Block)
import Cardano.Read.Ledger.Block.Block (fromConsensusBlock)
import Cardano.Read.Ledger.Block.Txs (getEraTransactions)
import Cardano.Read.Ledger.Eras.EraValue (applyEraFun)
import Cardano.Read.Ledger.Eras.KnownEras
    ( Byron
    , Era (..)
    , IsEra
    , theEra
    )
import Cardano.Read.Ledger.Tx.CBOR (serializeTx)
import Cardano.Read.Ledger.Tx.Inputs (Inputs (..), getEraInputs)
import Cardano.Read.Ledger.Tx.Outputs (Outputs (..), getEraOutputs)
import Cardano.Read.Ledger.Tx.Tx (Tx (..))
import Cardano.Read.Ledger.Tx.TxId (TxId (..), getEraTxId)
import Codec.CBOR.Decoding
    ( Decoder
    , decodeBreakOr
    , decodeListLenOrIndef
    , decodeMapLenOrIndef
    , decodeWithByteSpan
    , decodeWord
    )
import Codec.CBOR.Read (deserialiseFromBytes)
import Codec.CBOR.Term (decodeTerm)
import Control.Monad (replicateM, void)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Short qualified as SBS
import Data.Foldable (toList)
import Data.Maybe (fromMaybe)
import Data.Word (Word32)
import Lens.Micro ((^.))
import Lockness.Services.Archive.Node (blockPointOf)
import Lockness.Services.Archive.Types
    ( AssetId (..)
    , BlockFacts (..)
    , OutputFact (..)
    , OutputRef (..)
    , TxFact (..)
    )
import Lockness.Services.Archive.Types qualified as Types
import Ouroboros.Consensus.Block.Abstract (blockToIsEBB)
import Ouroboros.Consensus.Block.EBB (IsEBB (..))
import Ouroboros.Consensus.Byron.Ledger (ByronBlock (..))
import Ouroboros.Consensus.Cardano.Block qualified as C
import Ouroboros.Consensus.Cardano.Node ()
import Ouroboros.Consensus.Protocol.Praos.Header ()
import Ouroboros.Consensus.Shelley.Ledger.NetworkProtocolVersion ()
import Ouroboros.Consensus.Shelley.Ledger.SupportsProtocol ()

-- | Everything the scanner keeps from one block.
extractBlockFacts :: Block -> BlockFacts
extractBlockFacts block =
    BlockFacts
        { bfPoint = blockPointOf block
        , bfIsBoundary = case blockToIsEBB block of
            IsEBB -> True
            IsNotEBB -> False
        , bfTxs = carriedAsWritten block facts
        }
  where
    facts =
        applyEraFun
            (txFacts . getEraTransactions)
            (fromConsensusBlock block)

{- | A Byron transaction is read from the ledger without the bytes it was
written with, and re-encoded it can come out shorter, with another hash.
Its bytes, and its identifier, the hash of its body, are cut from the
block as the node sent it. The later eras keep, for every part of a
transaction, the bytes it was decoded from, and the identifier is the
hash of those.
-}
carriedAsWritten :: Block -> [TxFact] -> [TxFact]
carriedAsWritten block facts = case block of
    C.BlockByron byron ->
        zipWith
            ( \fact (txId, bytes) ->
                fact
                    { tfId = txId
                    , tfBytes = bytes
                    , tfOutputs = rekey txId <$> tfOutputs fact
                    }
            )
            facts
            (byronTransactions byron)
    _ -> facts

-- | An output of a transaction, under the identifier the block gives the transaction.
rekey :: Types.TxId -> OutputFact -> OutputFact
rekey txId out = out{ofRef = (ofRef out){orTx = txId}}

-- | The identifier and the wrapper of every transaction of a Byron block, as the block holds them.
byronTransactions :: ByronBlock -> [(Types.TxId, BS.ByteString)]
byronTransactions byron = case byronBlockRaw byron of
    ABOBBoundary _ -> []
    ABOBBlock blk ->
        let bytes = blockAnnotation blk
         in either (const []) snd $
                deserialiseFromBytes (wrappers bytes) (BL.fromStrict bytes)

wrappers :: BS.ByteString -> Decoder s [(Types.TxId, BS.ByteString)]
wrappers bytes = do
    _ <- decodeListLenOrIndef
    _ <- decodeTerm
    _ <- decodeListLenOrIndef
    count <- decodeListLenOrIndef
    case count of
        Just n -> replicateM n wrapper
        Nothing -> untilBreak
  where
    -- a wrapper holds the transaction and its witnesses
    wrapper = do
        ((from, to), start, end) <- decodeWithByteSpan $ do
            _ <- decodeListLenOrIndef
            ((), a, b) <- decodeWithByteSpan (void decodeTerm)
            void decodeTerm
            pure (a, b)
        pure (hashed (cut from to), cut start end)
    cut start end =
        BS.take
            (fromIntegral (end - start))
            (BS.drop (fromIntegral start) bytes)
    hashed body =
        Types.TxId
            (hashToBytes (hashWith id body :: Hash Blake2b_256 BS.ByteString))
    untilBreak = do
        done <- decodeBreakOr
        if done then pure [] else (:) <$> wrapper <*> untilBreak

-- | The transactions of a block, numbered in block order.
txFacts :: forall era. (IsEra era) => [Tx era] -> [TxFact]
txFacts txs =
    zipWith
        number
        [0 ..]
        ( case theEra @era of
            Byron -> byronTx <$> txs
            Shelley -> ledgerTx shelleyOps . unTx <$> txs
            Allegra -> ledgerTx shelleyOps . unTx <$> txs
            Mary -> ledgerTx maryOps . unTx <$> txs
            Alonzo -> ledgerTx alonzoOps . unTx <$> txs
            Babbage -> ledgerTx babbageOps . unTx <$> txs
            Conway -> ledgerTx babbageOps . unTx <$> txs
            Dijkstra -> ledgerTx babbageOps . unTx <$> txs
        )
  where
    number :: Word32 -> TxFact -> TxFact
    number position fact = fact{tfPosition = position}

-- Byron -----------------------------------------------------------

byronTx :: Tx Byron -> TxFact
byronTx tx =
    TxFact
        { tfId = txId
        , tfPosition = 0
        , tfValid = True
        , tfInputs = byronInput <$> toList ins
        , tfCollateralInputs = []
        , tfOutputs = zipWith (byronOutput txId) [0 ..] (toList outs)
        , tfCollateralReturn = Nothing
        , tfMint = []
        , tfBurned = []
        , tfBytes = BL.toStrict (serializeTx tx)
        }
  where
    Inputs ins = getEraInputs tx
    Outputs outs = getEraOutputs tx
    txId = Types.TxId (abstractHashToBytes (unTxIdByron (getEraTxId tx)))

unTxIdByron :: TxId Byron -> ByronUTxO.TxId
unTxIdByron = unTxId

byronInput :: ByronUTxO.TxIn -> OutputRef
byronInput (ByronUTxO.TxInUtxo hash ix) =
    OutputRef (Types.TxId (abstractHashToBytes hash)) (fromIntegral ix)

byronOutput :: Types.TxId -> Word32 -> ByronUTxO.TxOut -> OutputFact
byronOutput txId ix out@(ByronUTxO.TxOut address _) =
    OutputFact
        { ofRef = OutputRef txId ix
        , ofAddress =
            serialiseAddr (AddrBootstrap (BootstrapAddress address))
        , ofSize = fromIntegral (BS.length (serialize' byronVersion out))
        , ofAssets = []
        }
  where
    byronVersion = eraProtVerLow @Ledger.ByronEra

-- Shelley and later -------------------------------------------------

-- | What a ledger era adds to the basic reading.
data EraOps era = EraOps
    { eoAssets :: Ledger.TxOut era -> [AssetId]
    , eoMint :: Ledger.TxBody TopTx era -> [AssetId]
    , eoBurned :: Ledger.TxBody TopTx era -> [AssetId]
    , eoValid :: Ledger.Tx TopTx era -> Bool
    , eoCollateral :: Ledger.TxBody TopTx era -> [TxIn.TxIn]
    , eoCollateralReturn
        :: Ledger.TxBody TopTx era
        -> Maybe (Ledger.TxOut era)
    }

shelleyOps :: EraOps era
shelleyOps =
    EraOps
        { eoAssets = const []
        , eoMint = const []
        , eoBurned = const []
        , eoValid = const True
        , eoCollateral = const []
        , eoCollateralReturn = const Nothing
        }

maryOps
    :: (MaryEraTxBody era, Ledger.Value era ~ MaryValue)
    => EraOps era
maryOps =
    shelleyOps
        { eoAssets = \out ->
            let MaryValue _ assets = out ^. valueTxOutL
             in assetIds assets
        , eoMint = \body -> assetIds (body ^. mintTxBodyL)
        , eoBurned = \body -> burnedIds (body ^. mintTxBodyL)
        }

alonzoOps
    :: (AlonzoEraTx era, Ledger.Value era ~ MaryValue)
    => EraOps era
alonzoOps =
    maryOps
        { eoValid = \tx -> case tx ^. isValidTxL of
            IsValid valid -> valid
        , eoCollateral = \body ->
            toList (body ^. collateralInputsTxBodyL)
        }

babbageOps
    :: (BabbageEraTxBody era, AlonzoEraTx era, Ledger.Value era ~ MaryValue)
    => EraOps era
babbageOps =
    alonzoOps
        { eoCollateralReturn = \body ->
            strictMaybeToMaybe (body ^. collateralReturnTxBodyL)
        }

-- | The assets of a mint field whose quantity is negative.
burnedIds :: MultiAsset -> [AssetId]
burnedIds assets =
    [ AssetId
        (hashToBytes policy)
        (SBS.fromShort (assetNameBytes name))
    | (PolicyID (ScriptHash policy), name, quantity) <-
        flattenMultiAsset assets
    , quantity < 0
    ]

assetIds :: MultiAsset -> [AssetId]
assetIds assets =
    [ AssetId
        (hashToBytes policy)
        (SBS.fromShort (assetNameBytes name))
    | (PolicyID (ScriptHash policy), name, _) <- flattenMultiAsset assets
    ]

ledgerTx
    :: forall era
     . (EraTx era)
    => EraOps era
    -> Ledger.Tx TopTx era
    -> TxFact
ledgerTx ops tx =
    TxFact
        { tfId = txId
        , tfPosition = 0
        , tfValid = eoValid ops tx
        , tfInputs = ledgerInput <$> toList (body ^. inputsTxBodyL)
        , tfCollateralInputs =
            ledgerInput <$> eoCollateral ops body
        , tfOutputs =
            zipWith3
                (ledgerOutput @era ops txId)
                [0 ..]
                (map Just spans <> repeat Nothing)
                (toList (body ^. outputsTxBodyL))
        , tfCollateralReturn =
            ledgerOutput @era ops txId outputCount returnSpan
                <$> eoCollateralReturn ops body
        , tfMint = eoMint ops body
        , tfBurned = eoBurned ops body
        , tfBytes = serialize' (eraProtVerLow @era) tx
        }
  where
    body = tx ^. bodyTxL
    txId = ledgerTxId (txIdTxBody body)
    outputCount = fromIntegral (length (body ^. outputsTxBodyL))
    (spans, returnSpan) =
        fromMaybe
            ([], Nothing)
            (outputSpans (serialize' (eraProtVerLow @era) body))

ledgerTxId :: TxIn.TxId -> Types.TxId
ledgerTxId (TxIn.TxId safeHash) =
    Types.TxId (hashToBytes (extractHash safeHash))

ledgerInput :: TxIn.TxIn -> OutputRef
ledgerInput (TxIn.TxIn txId (TxIx ix)) =
    OutputRef (ledgerTxId txId) (fromIntegral ix)

ledgerOutput
    :: forall era
     . (EraTxOut era)
    => EraOps era
    -> Types.TxId
    -> Word32
    -> Maybe Word32
    -> Ledger.TxOut era
    -> OutputFact
ledgerOutput ops txId ix size out =
    OutputFact
        { ofRef = OutputRef txId ix
        , ofAddress = serialiseAddr (out ^. addrTxOutL)
        , ofSize =
            fromMaybe
                (fromIntegral (BS.length (serialize' (eraProtVerLow @era) out)))
                size
        , ofAssets = eoAssets ops out
        }

{- | The sizes, in the bytes the block carries them, of the outputs of a
transaction body and of its collateral return. The ledger holds a body
as it was decoded, and an output re-encoded may be shorter than the one
the block carries, so the sizes are read from the body's own bytes.
-}
outputSpans :: BS.ByteString -> Maybe ([Word32], Maybe Word32)
outputSpans body =
    either (const Nothing) (Just . snd) $
        deserialiseFromBytes bodyDecoder (BL.fromStrict body)

bodyDecoder :: Decoder s ([Word32], Maybe Word32)
bodyDecoder = do
    entries <- decodeMapLenOrIndef
    go entries [] Nothing
  where
    go remaining outputs returned = do
        done <- case remaining of
            Just 0 -> pure True
            Just _ -> pure False
            Nothing -> decodeBreakOr
        if done
            then pure (outputs, returned)
            else do
                key <- decodeWord
                let next = fmap (subtract 1) remaining
                case key of
                    1 -> do
                        spans <- outputList
                        go next spans returned
                    16 -> do
                        size <- span1
                        go next outputs (Just size)
                    _ -> do
                        _ <- decodeTerm
                        go next outputs returned
    outputList = do
        count <- decodeListLenOrIndef
        case count of
            Just n -> replicateM n span1
            Nothing -> indefinite
    indefinite = do
        done <- decodeBreakOr
        if done
            then pure []
            else (:) <$> span1 <*> indefinite
    span1 = do
        ((), start, end) <- decodeWithByteSpan (void decodeTerm)
        pure (fromIntegral (end - start))
