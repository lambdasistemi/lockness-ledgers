module Main (main) where

import Test.ColumnsSpec qualified as Columns
import Test.ConfigSpec qualified as Config
import Test.ExtractSpec qualified as Extract
import Test.FetchSpec qualified as Fetch
import Test.Hspec (hspec)
import Test.LineageSpec qualified as Lineage
import Test.ScanSpec qualified as Scan
import Test.StreamSpec qualified as Stream

main :: IO ()
main = hspec $ do
    Extract.spec
    Config.spec
    Columns.spec
    Scan.spec
    Stream.spec
    Fetch.spec
    Lineage.spec
