module Main (main) where

import Test.Hspec (hspec, it, shouldBe)

main :: IO ()
main = hspec $ it "starts" $ (1 :: Int) `shouldBe` 1
