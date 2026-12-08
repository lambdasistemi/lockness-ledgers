{- |
Module      : Test.Independent
Description : What a block says, read from its bytes without the ledger
License     : Apache-2.0
-}
module Test.Independent
    ( Expected (..)
    , ExpectedTx (..)
    , ExpectedOutput (..)
    , expectedFromWire
    , blake2b
    ) where

import Cardano.Crypto.Hash (Blake2b_256, Hash, hashToBytes, hashWith)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Maybe (fromMaybe)
import Data.Word (Word64)
import Test.Cbor

-- | What a block says, per transaction.
data Expected = Expected
    { exEra :: Word64
    -- ^ The era tag of the wire encoding: 0 and 1 Byron, 2 Shelley, and so on.
    , exTxs :: [ExpectedTx]
    }

data ExpectedTx = ExpectedTx
    { etId :: ByteString
    , etValid :: Bool
    , etInputs :: [(ByteString, Word64)]
    , etCollateralInputs :: [(ByteString, Word64)]
    , etOutputs :: [ExpectedOutput]
    , etCollateralReturn :: Maybe ExpectedOutput
    , etReferenceInputs :: [(ByteString, Word64)]
    , etMint :: [(ByteString, ByteString, Bool)]
    -- ^ Policy, name, and whether the amount is negative.
    , etBytes :: ByteString
    }

data ExpectedOutput = ExpectedOutput
    { eoAddress :: ByteString
    , eoSize :: Int
    , eoAssets :: [(ByteString, ByteString)]
    }

blake2b :: ByteString -> ByteString
blake2b bytes = hashToBytes (hashWith id bytes :: Hash Blake2b_256 ByteString)

{- | Read the wire encoding of a block: a tagged byte string holding
the era tag and the block.
-}
expectedFromWire :: ByteString -> Expected
expectedFromWire wire = case arrayItems inner of
    [eraItem, block] ->
        let era = unsignedValue eraItem
         in Expected era (txsOf era block)
    _ -> error "expectedFromWire: not an era and a block"
  where
    inner = byteStringValue (BS.drop 2 wire)

txsOf :: Word64 -> Item -> [ExpectedTx]
txsOf 0 _ = []
txsOf 1 block = case arrayItems block of
    [_, body, _] -> case arrayItems body of
        (payload : _) -> byronTx <$> arrayItems payload
        _ -> []
    _ -> error "txsOf: Byron block"
txsOf era block =
    case arrayItems block of
        (_header : bodies : witnesses : aux : rest) ->
            let invalid = case rest of
                    [indices] -> unsignedValue <$> arrayItems indices
                    _ -> []
                auxOf i =
                    fromMaybe (BS.pack [0xf6]) $
                        lookup i [(unsignedValue k, v) | (k, v) <- mapItems aux]
             in [ shelleyTx era (i `notElem` invalid) body wit (auxOf i)
                | (i, body, wit) <-
                    zip3 [0 ..] (arrayItems bodies) (arrayItems witnesses)
                ]
        _ -> error "txsOf: Shelley-family block"

-- Byron -------------------------------------------------------------

byronTx :: Item -> ExpectedTx
byronTx aux = case arrayItems aux of
    [tx, _witnesses] -> case arrayItems tx of
        (inputs : outputs : _) ->
            ExpectedTx
                { etId = blake2b tx
                , etValid = True
                , etInputs = byronInput <$> arrayItems inputs
                , etCollateralInputs = []
                , etOutputs = byronOutput <$> arrayItems outputs
                , etCollateralReturn = Nothing
                , etReferenceInputs = []
                , etMint = []
                , etBytes = aux
                }
        _ -> error "byronTx: transaction"
    _ -> error "byronTx: transaction and witnesses"

byronInput :: Item -> (ByteString, Word64)
byronInput item = case arrayItems item of
    [_kind, tagged] -> case arrayItems (byteStringValue (BS.drop 2 tagged)) of
        [txid, ix] -> (byteStringValue txid, unsignedValue ix)
        _ -> error "byronInput: reference"
    _ -> error "byronInput: input"

byronOutput :: Item -> ExpectedOutput
byronOutput item = case arrayItems item of
    [address, _lovelace] -> ExpectedOutput address (BS.length item) []
    _ -> error "byronOutput"

-- Shelley and later -----------------------------------------------------

shelleyTx :: Word64 -> Bool -> Item -> Item -> Item -> ExpectedTx
shelleyTx era valid body witnesses aux =
    ExpectedTx
        { etId = blake2b body
        , etValid = valid
        , etInputs = maybe [] inputRefs (field 0)
        , etCollateralInputs = maybe [] inputRefs (field 13)
        , etOutputs = maybe [] (map output . arrayItems) (field 1)
        , etCollateralReturn = output <$> field 16
        , etReferenceInputs = maybe [] inputRefs (field 18)
        , etMint = maybe [] mint (field 9)
        , etBytes =
            BS.concat
                ( [BS.pack [if era >= 5 then 0x84 else 0x83], body, witnesses]
                    <> [BS.pack [if valid then 0xf5 else 0xf4] | era >= 5]
                    <> [aux]
                )
        }
  where
    fields = [(unsignedValue k, v) | (k, v) <- mapItems body]
    field key = lookup key fields

-- | The elements of an array that may be wrapped in a set tag.
elements :: Item -> [Item]
elements item
    | BS.take 2 item == BS.pack [0xd9, 0x01] = arrayItems (BS.drop 3 item)
    | otherwise = arrayItems item

inputRefs :: Item -> [(ByteString, Word64)]
inputRefs item =
    [ (byteStringValue txid, unsignedValue ix)
    | ref <- elements item
    , [txid, ix] <- [arrayItems ref]
    ]

output :: Item -> ExpectedOutput
output item
    | BS.head item >= 0xa0 && BS.head item < 0xc0 =
        let fields = [(unsignedValue k, v) | (k, v) <- mapItems item]
         in ExpectedOutput
                ( byteStringValue
                    (fromMaybe (error "output: address") (lookup 0 fields))
                )
                (BS.length item)
                (maybe [] assets (lookup 1 fields))
    | otherwise = case arrayItems item of
        (address : value : _) ->
            ExpectedOutput
                (byteStringValue address)
                (BS.length item)
                (assets value)
        _ -> error "output"

-- | The assets of a value: nothing for a bare amount.
assets :: Item -> [(ByteString, ByteString)]
assets value
    | BS.head value >= 0x80 && BS.head value < 0xa0 = case arrayItems value of
        [_, multiAsset] -> policyNames multiAsset
        _ -> []
    | otherwise = []

policyNames :: Item -> [(ByteString, ByteString)]
policyNames multiAsset =
    [ (byteStringValue policy, byteStringValue name)
    | (policy, names) <- mapItems multiAsset
    , (name, _) <- mapItems names
    ]

mint :: Item -> [(ByteString, ByteString, Bool)]
mint multiAsset =
    [ ( byteStringValue policy
      , byteStringValue name
      , BS.head amount >= 0x20 && BS.head amount < 0x40
      )
    | (policy, names) <- mapItems multiAsset
    , (name, amount) <- mapItems names
    ]

deriving stock instance Show ExpectedTx

deriving stock instance Show ExpectedOutput

deriving stock instance Show Expected
