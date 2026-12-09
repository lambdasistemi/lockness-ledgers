{- |
Module      : Test.ColumnsSpec
Description : The rows of the archive columns
License     : Apache-2.0
-}
module Test.ColumnsSpec (spec) where

import Data.ByteString qualified as BS
import Lockness.Services.Archive.Columns
import Lockness.Services.Archive.Types
import Test.Hspec

spec :: Spec
spec = describe "a block row" $ do
    let hash = BS.replicate 32 7
        row = BlockRow hash (After (BlockPoint 9 (BS.replicate 32 3))) 5
    it "keeps the sizes of the side files through its bytes" $
        decodeBlockRow (encodeBlockRow (row (Just (SideLengths 11 22))))
            `shouldBe` Just (row (Just (SideLengths 11 22)))
    it "reads a row written before the sizes were recorded as having none" $
        decodeBlockRow
            ( BS.take
                (BS.length (encodeBlockRow (row (Just (SideLengths 1 2)))) - 16)
                (encodeBlockRow (row (Just (SideLengths 1 2))))
            )
            `shouldBe` Just (row Nothing)
    it "refuses bytes cut anywhere else" $
        decodeBlockRow
            (BS.take 40 (encodeBlockRow (row (Just (SideLengths 1 2)))))
            `shouldBe` Nothing
