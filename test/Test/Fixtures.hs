{- |
Module      : Test.Fixtures
Description : The real blocks the tests read
License     : Apache-2.0
-}
module Test.Fixtures
    ( Fixture (..)
    , fixture
    , fixtureNames
    , byronEpochSlotsOf
    ) where

import Cardano.Node.Client.Types (Block)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.List (sort)
import Data.Maybe (fromMaybe)
import Data.Word (Word64)
import Lockness.Services.Archive.Node (decodeBlock)
import System.Directory (doesDirectoryExist, listDirectory)
import System.Environment (lookupEnv)
import System.FilePath (dropExtension, takeExtension, (</>))

-- | A block as the node sent it and as the code reads it.
data Fixture = Fixture
    { fxName :: String
    , fxWire :: ByteString
    , fxBlock :: Block
    }

-- | Every network's Byron epoch length is the same for the fixtures.
byronEpochSlotsOf :: Word64
byronEpochSlotsOf = 21600

fixtureDirectory :: IO FilePath
fixtureDirectory = do
    fromEnvironment <- lookupEnv "ARCHIVE_FIXTURES"
    pure (fromMaybe "test/fixtures" fromEnvironment </> "blocks")

-- | The names of the fixtures, in order.
fixtureNames :: IO [String]
fixtureNames = do
    dir <- fixtureDirectory
    present <- doesDirectoryExist dir
    files <- if present then listDirectory dir else pure []
    pure (sort [dropExtension f | f <- files, takeExtension f == ".bin"])

-- | Read one fixture by name.
fixture :: String -> IO Fixture
fixture name = do
    dir <- fixtureDirectory
    wire <- BS.readFile (dir </> name <> ".bin")
    case decodeBlock byronEpochSlotsOf wire of
        Right block -> pure (Fixture name wire block)
        Left err -> fail ("fixture " <> name <> ": " <> err)
