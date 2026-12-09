{- |
Module      : Main
Description : Archive and lineage scanner executable
License     : Apache-2.0
-}
module Main (main) where

import Data.Aeson ((.=))
import Data.Aeson qualified as Aeson
import Data.Aeson.Encode.Pretty qualified as Pretty
import Data.ByteString qualified as BS
import Data.ByteString.Base16 qualified as Base16
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Set qualified as Set
import Data.Text qualified as Text
import Data.Time.Clock (UTCTime)
import Data.Word (Word32, Word64)
import Lockness.Ledgers.Archive.Node
    ( NodeConnection (..)
    , blockPointOf
    , encodeBlock
    , nodeAtSocket
    )
import Lockness.Ledgers.Archive.Scan
    ( ScanConfig (..)
    , ScanSummary (..)
    , StartPoint (..)
    , freeBytesOf
    , runScan
    )
import Lockness.Ledgers.Archive.Types
    ( ArchiveFilters (..)
    , BlockPoint (..)
    , Predecessor (..)
    )
import Options.Applicative
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)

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

data ScanOptions = ScanOptions
    { soNetwork :: Network
    , soDatabase :: FilePath
    , soOutputDir :: FilePath
    , soFrom :: Maybe (Word64, String)
    , soPolicies :: [String]
    , soAddresses :: [String]
    , soWindowStart :: Word64
    , soStopAtTip :: Bool
    , soStabilityWindow :: Word64
    , soDiskFloorGiB :: Integer
    }

data Command
    = Scan ScanOptions
    | FetchBlock FetchOptions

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

scanOptions :: Parser ScanOptions
scanOptions =
    ScanOptions
        <$> option networkReader (long "network" <> metavar "NETWORK")
        <*> strOption (long "database" <> metavar "DIR")
        <*> strOption (long "output-dir" <> metavar "DIR")
        <*> optional
            ( (,)
                <$> option auto (long "from-slot" <> metavar "SLOT")
                <*> strOption (long "from-hash" <> metavar "HEX")
            )
        <*> many (strOption (long "policy" <> metavar "HEX"))
        <*> many (strOption (long "address" <> metavar "HEX"))
        <*> option
            auto
            (long "window-start-slot" <> metavar "SLOT" <> value maxBound)
        <*> switch (long "stop-at-tip")
        <*> option
            auto
            (long "stability-window" <> metavar "SLOTS" <> value 129600)
        <*> option auto (long "disk-floor-gib" <> metavar "GIB" <> value 30)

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
            "scan"
            ( info
                (Scan <$> scanOptions)
                (progDesc "Follow a network and build the archive database")
            )
            <> command
                "fetch-block"
                ( info
                    (FetchBlock <$> fetchOptions)
                    (progDesc "Write the block after a given block to a file")
                )
        )

main :: IO ()
main = do
    command' <-
        execParser
            ( info
                (commandParser <**> helper)
                (progDesc "Archive and lineage scanner")
            )
    case command' of
        Scan options -> runScanCommand options
        FetchBlock options -> runFetchBlock options

decodeHex :: String -> IO BS.ByteString
decodeHex text = case Base16.decode (BC.pack text) of
    Right bytes -> pure bytes
    Left err -> ioError (userError ("not hexadecimal: " <> text <> ": " <> err))

runScanCommand :: ScanOptions -> IO ()
runScanCommand options = do
    policies <- mapM decodeHex (soPolicies options)
    addresses <- mapM decodeHex (soAddresses options)
    start <- case soFrom options of
        Nothing -> pure FromOrigin
        Just (slot, hash) -> FromPoint . BlockPoint slot <$> decodeHex hash
    let network = soNetwork options
        config =
            ScanConfig
                { scNetworkMagic = networkMagic network
                , scSocket = socketPath network
                , scDatabase = soDatabase options
                , scOutputDir = soOutputDir options
                , scStart = start
                , scFilters =
                    ArchiveFilters
                        (Set.fromList policies)
                        (Set.fromList addresses)
                , scWindowStart = soWindowStart options
                , scByronEpochSlots = byronEpochSlots network
                , scSecurityParam = 2160
                , scStabilityWindow = soStabilityWindow options
                , scStopAtTip = soStopAtTip options
                , scDiskFloorBytes = soDiskFloorGiB options * 1024 * 1024 * 1024
                , scFreeBytes = freeBytesOf
                , scLog = hPutStrLn stderr
                }
    summary <- runScan config
    let json = Pretty.encodePretty (summaryJson network summary)
    BL.writeFile (soOutputDir options </> "scan-summary.json") json
    BL.putStr json
    putStrLn ""

summaryJson :: Network -> ScanSummary -> Aeson.Value
summaryJson network summary =
    Aeson.object
        [ "network" .= networkName network
        , "blocks" .= ssBlocks summary
        , "transactions" .= ssTransactions summary
        , "outputs_created" .= ssOutputsCreated summary
        , "first" .= (pointJson <$> ssFirst summary)
        , "last" .= (pointJson <$> ssLast summary)
        , "started_utc" .= (ssStarted summary :: UTCTime)
        , "finished_utc" .= (ssFinished summary :: UTCTime)
        , "seconds" .= ssSeconds summary
        , "reached_tip" .= ssReachedTip summary
        , "live_outputs" .= ssLiveOutputs summary
        ]

pointJson :: BlockPoint -> Aeson.Value
pointJson (BlockPoint slot hash) =
    Aeson.object
        [ "slot" .= slot
        , "block_hash" .= Text.pack (BC.unpack (Base16.encode hash))
        ]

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
