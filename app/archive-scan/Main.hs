{- |
Module      : Main
Description : Archive and lineage scanner executable
License     : Apache-2.0
-}
module Main (main) where

import Lockness.Ledgers.Archive.Columns (archiveFamilies)

-- | Entry point.
main :: IO ()
main =
    putStrLn
        ("archive-scan: " <> show (length archiveFamilies) <> " columns")
