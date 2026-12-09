{- |
Module      : Test.ExtractSpec
Description : Extraction against what the blocks say, Byron to Conway
License     : Apache-2.0
-}
module Test.ExtractSpec (spec) where

import Control.Monad (forM_)
import Data.List (sort)
import Data.Maybe (isJust)
import Data.Set qualified as Set
import Lockness.Services.Archive.Extract (extractBlockFacts)
import Lockness.Services.Archive.Node (decodeBlock)
import Lockness.Services.Archive.Types
import Test.Fixtures
import Test.Hspec
import Test.Independent
import Test.Mutate

spec :: Spec
spec = describe "block extraction" $ do
    names <- runIO fixtureNames
    fixtures <- runIO (mapM fixture names)

    it "has a fixture for every era" $
        Set.fromList [exEra (expectedFromWire (fxWire fx)) | fx <- fixtures]
            `shouldBe` Set.fromList [0 .. 7]

    it "the fixtures carry every feature the extraction must read" $ do
        let txs = concatMap (exTxs . expectedFromWire . fxWire) fixtures
        all etValid txs `shouldBe` False
        any (isJust . etCollateralReturn) txs
            `shouldBe` True
        all (null . etCollateralInputs) txs `shouldBe` False
        all (null . etMint) txs `shouldBe` False
        all (all (null . eoAssets) . etOutputs) txs `shouldBe` False
        any (any (\(_, _, burn) -> burn) . etMint) txs `shouldBe` True

    forM_ names $ \name ->
        it ("reads " <> name <> " as the block says") $ do
            fx <- fixture name
            let facts = extractBlockFacts (fxBlock fx)
                expected = expectedFromWire (fxWire fx)
                txs = bfTxs facts
            bfIsBoundary facts `shouldBe` (exEra expected == 0)
            length txs `shouldBe` length (exTxs expected)
            forM_ (zip3 [0 ..] txs (exTxs expected)) $ \(position, got, want) -> do
                tfPosition got `shouldBe` position
                unTxId (tfId got) `shouldBe` etId want
                tfValid got `shouldBe` etValid want
                sort (refPair <$> tfInputs got) `shouldBe` sort (etInputs want)
                sort (refPair <$> tfCollateralInputs got)
                    `shouldBe` sort (etCollateralInputs want)
                map outputPair (tfOutputs got)
                    `shouldBe` map expectedPair (etOutputs want)
                map outputPair (maybe [] pure (tfCollateralReturn got))
                    `shouldBe` map expectedPair (maybe [] pure (etCollateralReturn want))
                map (orIndex . ofRef) (tfOutputs got)
                    `shouldBe` [0 .. fromIntegral (length (tfOutputs got)) - 1]
                map (orTx . ofRef) (tfOutputs got)
                    `shouldBe` map (const (tfId got)) (tfOutputs got)
                map (orIndex . ofRef) (maybe [] pure (tfCollateralReturn got))
                    `shouldBe` [ fromIntegral (length (tfOutputs got))
                               | Just _ <- [tfCollateralReturn got]
                               ]
                Set.fromList [(aiPolicy a, aiName a) | a <- tfMint got]
                    `shouldBe` Set.fromList [(p, n) | (p, n, _) <- etMint want]
                Set.fromList [(aiPolicy a, aiName a) | a <- tfBurned got]
                    `shouldBe` Set.fromList [(p, n) | (p, n, True) <- etMint want]
                tfBytes got `shouldBe` etBytes want
    forM_
        [
            ( "byron-three-tx-mainnet"
            , "the wrapper of a transaction"
            , False
            , widenedByron
            )
        ,
            ( "byron-three-tx-mainnet"
            , "the body of a transaction"
            , True
            , widenedByronBody
            )
        ,
            ( "conway-reference-inputs"
            , "a body and a witness set"
            , True
            , widenedShelleyFamily
            )
        ]
        $ \(name, what, idChanges, widen) ->
            it
                ( "keeps the bytes and the identifier the block carries when a length is not written the shortest way: "
                    <> what
                    <> " in "
                    <> name
                )
                $ do
                    fx <- fixture name
                    let widened = widen (fxWire fx)
                    block <- either fail pure (decodeBlock byronEpochSlotsOf widened)
                    let facts = extractBlockFacts block
                        want = exTxs (expectedFromWire widened)
                        canonical = exTxs (expectedFromWire (fxWire fx))
                    map (unTxId . tfId) (bfTxs facts) `shouldBe` map etId want
                    map (map (orTx . ofRef) . tfOutputs) (bfTxs facts)
                        `shouldBe` [map (const (TxId (etId t))) (etOutputs t) | t <- want]
                    map tfBytes (bfTxs facts) `shouldBe` map etBytes want
                    map tfBytes (bfTxs facts) `shouldNotBe` map etBytes canonical
                    (map etId want /= map etId canonical) `shouldBe` idChanges
  where
    refPair (OutputRef tx ix) = (unTxId tx, fromIntegral ix)
    outputPair o =
        ( ofAddress o
        , fromIntegral (ofSize o) :: Int
        , Set.fromList [(aiPolicy a, aiName a) | a <- ofAssets o]
        )
    expectedPair o = (eoAddress o, eoSize o, Set.fromList (eoAssets o))
