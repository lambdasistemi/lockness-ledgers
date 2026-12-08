{- |
Module      : Test.StreamSpec
Description : The change stream, the statistics and the live output list
License     : Apache-2.0
-}
module Test.StreamSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString.Base16 qualified as Base16
import Data.ByteString.Char8 qualified as BC
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Word (Word64)
import Lockness.Ledgers.Archive.Stream
import Lockness.Ledgers.Archive.Types
import System.FilePath ((</>))
import Test.Archive
import Test.Fixtures
import Test.Hspec
import Test.Independent

run :: [String]
run =
    ["babbage-run-1", "babbage-run-2", "babbage-run-3", "babbage-run-4"]

hex :: ByteString -> String
hex = BC.unpack . Base16.encode

created :: ExpectedTx -> [ExpectedOutput]
created t
    | etValid t = etOutputs t
    | otherwise = maybe [] pure (etCollateralReturn t)

consumed :: ExpectedTx -> [(ByteString, Word64)]
consumed t = sort (if etValid t then etInputs t else etCollateralInputs t)

refText :: ByteString -> Word64 -> String
refText tx ix = hex tx <> "#" <> show ix

-- | The lines the change stream holds for a block.
changeBlock :: Recorded -> [ExpectedTx] -> String
changeBlock r txs =
    "B\t"
        <> show (bpSlot (rcPoint r))
        <> "\t"
        <> hex (bpHash (rcPoint r))
        <> "\n"
        <> concat
            [ "C\t"
                <> refText (etId t) ix
                <> "\t"
                <> show (eoSize o)
                <> "\t"
                <> hex (eoAddress o)
                <> "\n"
            | t <- txs
            , (ix, o) <- zip [0 ..] (created t)
            ]
        <> concat
            ["S\t" <> refText tx ix <> "\n" | t <- txs, (tx, ix) <- consumed t]

-- | The line the statistics file holds for a block.
statsBlock :: Recorded -> [ExpectedTx] -> String
statsBlock r txs =
    show (bpSlot (rcPoint r))
        <> "\t"
        <> hex (bpHash (rcPoint r))
        <> "\t"
        <> show (length txs)
        <> "\t"
        <> show (sum (length . created <$> txs))
        <> "\t"
        <> show (sum [eoSize o | t <- txs, o <- created t])
        <> "\t"
        <> show (sum (length . consumed <$> txs))
        <> "\n"

spec :: Spec
spec = describe "the change stream and the statistics" $ do
    fixtures <- runIO (mapM fixture run)
    records <- runIO recorded
    let located fx = records Map.! fxName fx
        txsOf = exTxs . expectedOf
        blocks = [(located fx, txsOf fx) | fx <- fixtures]
        windowStart = bpSlot (rcPoint (fst (blocks !! 1)))
        write dir start upTo = do
            streams <- openStreams dir start
            forM_ (take upTo fixtures) (appendBlock streams . factsOf)
            closeStreams streams

    it
        "lists every created and consumed output of a block inside the window"
        $ withTempDirectory
        $ \dir -> do
            write dir windowStart 4
            change <- readFile (changeStreamPath dir)
            change `sameLines` concatMap (uncurry changeBlock) (drop 1 blocks)
            length change `shouldSatisfy` (> 1000)

    it
        "keeps no block before the window in the change stream, and every block in the statistics"
        $ withTempDirectory
        $ \dir -> do
            write dir windowStart 4
            stats <- readFile (statsPath dir)
            stats `sameLines` concatMap (uncurry statsBlock) blocks

    it "cuts both files back to the last block at or below a slot" $
        withTempDirectory $ \dir -> do
            write dir 0 4
            cutAfter dir (bpSlot (rcPoint (fst (blocks !! 1))))
            readFile (changeStreamPath dir)
                >>= (`shouldBe` concatMap (uncurry changeBlock) (take 2 blocks))
            readFile (statsPath dir)
                >>= (`shouldBe` concatMap (uncurry statsBlock) (take 2 blocks))

    it "cuts nothing when the slot is at or above the last block" $
        withTempDirectory $ \dir -> do
            write dir 0 4
            contents <- readFile (changeStreamPath dir)
            length contents `shouldSatisfy` (> 0)
            cutAfter dir (bpSlot (rcPoint (fst (last blocks))))
            readFile (changeStreamPath dir) >>= (`shouldBe` contents)

    it "cuts everything when the slot is below the first block" $
        withTempDirectory $ \dir -> do
            write dir 0 4
            statsBefore <- readFile (statsPath dir)
            length statsBefore `shouldSatisfy` (> 0)
            cutAfter dir 0
            readFile (changeStreamPath dir) >>= (`shouldBe` "")
            readFile (statsPath dir) >>= (`shouldBe` "")

    it "appends again after a cut as if the cut blocks never came" $
        withTempDirectory $ \dir -> do
            write dir 0 3
            cutAfter dir (bpSlot (rcPoint (fst (blocks !! 0))))
            streams <- openStreams dir 0
            appendBlock streams (factsOf (fixtures !! 3))
            closeStreams streams
            readFile (statsPath dir)
                >>= ( `shouldBe`
                        concatMap (uncurry statsBlock) [blocks !! 0, blocks !! 3]
                    )

    it "cuts the files while they are open and goes on appending" $
        withTempDirectory $ \dir -> do
            streams <- openStreams dir 0
            forM_ (take 3 fixtures) (appendBlock streams . factsOf)
            cutStreams streams (bpSlot (rcPoint (fst (blocks !! 0))))
            appendBlock streams (factsOf (fixtures !! 3))
            closeStreams streams
            readFile (statsPath dir)
                >>= ( `sameLines` concatMap (uncurry statsBlock) [blocks !! 0, blocks !! 3]
                    )
            readFile (changeStreamPath dir)
                >>= ( `sameLines` concatMap (uncurry changeBlock) [blocks !! 0, blocks !! 3]
                    )

    it
        "lists the outputs created in the window and still unspent at its end"
        $ withTempDirectory
        $ \dir -> do
            write dir windowStart 4
            count <- liveOutputList (changeStreamPath dir) (dir </> "outputs.txt")
            listed <- lines <$> readFile (dir </> "outputs.txt")
            let inWindow = concatMap snd (drop 1 blocks)
                spent =
                    Set.fromList
                        [ refText tx ix
                        | t <- inWindow
                        , (tx, ix) <- consumed t
                        ]
                expected =
                    [ refText (etId t) ix <> " " <> hex (eoAddress o)
                    | t <- inWindow
                    , (ix, o) <- zip [0 ..] (created t)
                    , not (refText (etId t) ix `Set.member` spent)
                    ]
            listed `shouldBe` expected
            count `shouldBe` length expected
            length expected `shouldSatisfy` (> 0)
            length expected
                `shouldSatisfy` (< sum [length (created t) | t <- inWindow])
