module Main (main) where

import Test.ExtractSpec qualified as Extract
import Test.Hspec (hspec)
import Test.ScanSpec qualified as Scan
import Test.StreamSpec qualified as Stream

main :: IO ()
main = hspec $ do
    Extract.spec
    Scan.spec
    Stream.spec
