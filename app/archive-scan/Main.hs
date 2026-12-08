{- |
Module      : Main
Description : Archive and lineage scanner executable
License     : Apache-2.0
-}
module Main (main) where

import Data.ByteString qualified as BS
import Data.ByteString.Base16 qualified as Base16
import Data.ByteString.Char8 qualified as BC
import Data.Word (Word32, Word64)
import Lockness.Ledgers.Archive.Node
    ( NodeConnection (..)
    , blockPointOf
    , encodeBlock
    , nodeAtSocket
    )
import Lockness.Ledgers.Archive.Types
    ( BlockPoint (..)
    , Predecessor (..)
    )
import Options.Applicative
import System.FilePath ((</>))

-- | The networks the scanner knows.
data Network = Mainnet | Preprod | Preview
    deriving stock (Eq, Show)

networkName :: Network -> String
networkName = \case
    Mainnet -> "mainnet"
    Preprod -> "preprod"
    Preview -> "preview"

networkMagic :: Network -> Word32
networkMagic = \case
    Mainnet -> 764824073
    Preprod -> 1
    Preview -> 2

byronEpochSlots :: Network -> Word64
byronEpochSlots = \case
    Mainnet -> 21600
    Preprod -> 21600
    Preview -> 4320

-- | The only way to the node: its node-to-client socket.
socketPath :: Network -> FilePath
socketPath network =
    "/srv/prod-hot/cardano" </> networkName network </> "ipc/node.socket"

newtype Command = FetchBlock FetchOptions

data FetchOptions = FetchOptions
    { foNetwork :: Network
    , foAfter :: Maybe (Word64, String)
    , foOutput :: FilePath
    }

networkReader :: ReadM Network
networkReader = eitherReader $ \case
    "mainnet" -> Right Mainnet
    "preprod" -> Right Preprod
    "preview" -> Right Preview
    other -> Left ("unknown network " <> other)

fetchOptions :: Parser FetchOptions
fetchOptions =
    FetchOptions
        <$> option networkReader (long "network" <> metavar "NETWORK")
        <*> optional
            ( (,)
                <$> option auto (long "after-slot" <> metavar "SLOT")
                <*> strOption (long "after-hash" <> metavar "HEX")
            )
        <*> strOption (long "output" <> metavar "FILE")

commandParser :: Parser Command
commandParser =
    hsubparser
        ( command
            "fetch-block"
            ( info
                (FetchBlock <$> fetchOptions)
                (progDesc "Write the block after a given block to a file")
            )
        )

main :: IO ()
main = do
    FetchBlock options <-
        execParser
            ( info
                (commandParser <**> helper)
                (progDesc "Archive and lineage scanner")
            )
    runFetchBlock options

decodeHex :: String -> IO BS.ByteString
decodeHex text = case Base16.decode (BC.pack text) of
    Right bytes -> pure bytes
    Left err -> ioError (userError ("not hexadecimal: " <> text <> ": " <> err))

runFetchBlock :: FetchOptions -> IO ()
runFetchBlock options = do
    predecessor <- case foAfter options of
        Nothing -> pure AtOrigin
        Just (slot, hash) -> After . BlockPoint slot <$> decodeHex hash
    let network = foNetwork options
        node =
            nodeAtSocket
                (networkMagic network)
                (byronEpochSlots network)
                (socketPath network)
    result <- readBlockAfter node predecessor
    case result of
        Left refusal -> ioError (userError (show refusal))
        Right block -> do
            BS.writeFile
                (foOutput options)
                (encodeBlock (byronEpochSlots network) block)
            let BlockPoint slot hash = blockPointOf block
            putStrLn (show slot <> " " <> BC.unpack (Base16.encode hash))
