{- |
Module      : Main
Description : Archive and lineage scanner executable
License     : Apache-2.0
-}
module Main (main) where

import Control.Monad (forM)
import Data.Aeson ((.=))
import Data.Aeson qualified as Aeson
import Data.Aeson.Encode.Pretty qualified as Pretty
import Data.Bits (shiftR, xor)
import Data.ByteString qualified as BS
import Data.ByteString.Base16 qualified as Base16
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.List (intercalate)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Time.Clock (UTCTime)
import Data.Word (Word32, Word64)
import Lockness.Ledgers.Archive.Columns
    ( ArchiveSizes (..)
    , AssetTxKey (..)
    , ColumnSize (..)
    , TxLocation (..)
    , archiveSizes
    )
import Lockness.Ledgers.Archive.Fetch
    ( ArchiveReader (..)
    , FetchTimings (..)
    , FetchedTx (..)
    , fetchTransaction
    , withArchiveReader
    )
import Lockness.Ledgers.Archive.Lineage
    ( LineageOutcome (..)
    , LineageWalk (..)
    , ReadbackSummary (..)
    , ReplaySummary (..)
    , checkpointReadback
    , replayLineageSet
    , walkLineage
    )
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
    , AssetId (..)
    , BlockPoint (..)
    , OutputFact (..)
    , OutputRef (..)
    , Predecessor (..)
    , TxFact (..)
    , TxId (..)
    )
import Options.Applicative
import System.Directory
    ( doesDirectoryExist
    , getFileSize
    , listDirectory
    )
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
    | Sizes QueryOptions
    | FetchSample SampleOptions
    | LineageSample LineageOptions

-- | The network and the database every query reads.
data QueryOptions = QueryOptions
    { qoNetwork :: Network
    , qoDatabase :: FilePath
    }

data SampleOptions = SampleOptions
    { spQuery :: QueryOptions
    , spCount :: Int
    , spSeed :: Word64
    , spOutput :: FilePath
    }

data LineageOptions = LineageOptions
    { loQuery :: QueryOptions
    , loPolicy :: String
    , loOutput :: FilePath
    }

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
            <> command
                "sizes"
                ( info
                    (Sizes <$> queryOptions)
                    (progDesc "Count the entries and bytes of every column of an archive")
                )
            <> command
                "fetch-sample"
                ( info
                    (FetchSample <$> sampleOptions)
                    ( progDesc "Fetch transactions drawn from the index and time each stage"
                    )
                )
            <> command
                "lineage-sample"
                ( info
                    (LineageSample <$> lineageOptions)
                    (progDesc "Walk, read back and replay the lineages of a policy")
                )
        )

queryOptions :: Parser QueryOptions
queryOptions =
    QueryOptions
        <$> option networkReader (long "network" <> metavar "NETWORK")
        <*> strOption (long "database" <> metavar "DIR")

sampleOptions :: Parser SampleOptions
sampleOptions =
    SampleOptions
        <$> queryOptions
        <*> option auto (long "count" <> metavar "N")
        <*> option auto (long "seed" <> metavar "N" <> value 1)
        <*> strOption (long "output" <> metavar "FILE")

lineageOptions :: Parser LineageOptions
lineageOptions =
    LineageOptions
        <$> queryOptions
        <*> strOption (long "policy" <> metavar "HEX")
        <*> strOption (long "output" <> metavar "FILE")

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
        Sizes options -> runSizes options
        FetchSample options -> runFetchSample options
        LineageSample options -> runLineageSample options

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

nodeOf :: Network -> NodeConnection
nodeOf network =
    nodeAtSocket
        (networkMagic network)
        (byronEpochSlots network)
        (socketPath network)

hex :: BS.ByteString -> String
hex = BC.unpack . Base16.encode

pointJson :: BlockPoint -> Aeson.Value
pointJson (BlockPoint slot hash) =
    Aeson.object ["slot" .= slot, "block_hash" .= hex hash]

printJson :: Aeson.Value -> IO ()
printJson json = BL.putStr (Pretty.encodePretty json) >> putStrLn ""

-- | The bytes of the files under a directory.
directoryBytes :: FilePath -> IO Integer
directoryBytes dir = do
    names <- listDirectory dir
    sum
        <$> mapM
            ( \name -> do
                let path = dir </> name
                isDir <- doesDirectoryExist path
                if isDir then directoryBytes path else toInteger <$> getFileSize path
            )
            names

runSizes :: QueryOptions -> IO ()
runSizes options = do
    sizes <- archiveSizes (qoDatabase options)
    bytes <- directoryBytes (qoDatabase options)
    printJson $
        Aeson.object
            [ "network" .= networkName (qoNetwork options)
            , "chain_point" .= (pointJson <$> asNewest sizes)
            , "directory_bytes" .= bytes
            , "columns"
                .= [ Aeson.object
                    [ "name" .= csName c
                    , "entries" .= csEntries c
                    , "key_bytes" .= csKeyBytes c
                    , "value_bytes" .= csValueBytes c
                    ]
                   | c <- asColumns sizes
                   ]
            ]

-- | Sixty-four bits from a counter, well mixed (splitmix64).
mix :: Word64 -> Word64
mix x = z3 `xor` (z3 `shiftR` 31)
  where
    z1 = x + 0x9e3779b97f4a7c15
    z2 = (z1 `xor` (z1 `shiftR` 30)) * 0xbf58476d1ce4e5b9
    z3 = (z2 `xor` (z2 `shiftR` 27)) * 0x94d049bb133111eb

-- | A key of the index drawn by seed and number.
sampleKey :: Word64 -> Int -> TxId
sampleKey seed i =
    TxId . BS.pack . concat $
        [ [fromIntegral (w `shiftR` (8 * b)) | b <- [0 .. 7]]
        | k <- [0 .. 3]
        , let w = mix (mix seed + fromIntegral i * 4 + k)
        ]

-- | The first indexed identifier at or after a key, wrapping to the start.
drawn :: ArchiveReader -> TxId -> IO (Maybe TxId)
drawn reader key = do
    found <- readTxIdAtOrAfter reader key
    maybe
        (readTxIdAtOrAfter reader (TxId (BS.replicate 32 0)))
        (pure . Just)
        found

runFetchSample :: SampleOptions -> IO ()
runFetchSample options = withArchiveReader (qoDatabase query) $ \reader -> do
    point <- readNewestPoint reader
    rows <- forM [0 .. spCount options - 1] $ \i -> do
        chosen <- drawn reader (sampleKey (spSeed options) i)
        case chosen of
            Nothing -> pure ("", "no transaction indexed")
            Just txId -> do
                result <- fetchTransaction reader node txId
                pure $ case result of
                    Right got ->
                        let FetchTimings index block extract = ftxTimings got
                         in ( hex (unTxId txId)
                            , unwords
                                [ "ok"
                                , show (tlSlot (ftxLocation got))
                                , show (ftxValid got)
                                , show (BS.length (ftxBytes got))
                                , show index
                                , show block
                                , show extract
                                , show (index + block + extract)
                                ]
                            )
                    Left refusal -> (hex (unTxId txId), "refused " <> show refusal)
    writeFile (spOutput options) . unlines $
        "transaction\tstatus\tslot\tvalid\tbytes\tindex_s\tblock_s\textract_s\ttotal_s"
            : [tx <> "\t" <> intercalate "\t" (words row) | (tx, row) <- rows]
    printJson $
        Aeson.object
            [ "network" .= networkName (qoNetwork query)
            , "chain_point" .= (pointJson <$> point)
            , "seed" .= spSeed options
            , "requested" .= spCount options
            , "answered" .= length [() | (_, row) <- rows, take 2 row == "ok"]
            , "refused" .= length [() | (_, row) <- rows, take 2 row /= "ok"]
            ]
  where
    query = spQuery options
    node = nodeOf (qoNetwork query)

runLineageSample :: LineageOptions -> IO ()
runLineageSample options = do
    policy <- decodeHex (loPolicy options)
    withArchiveReader (qoDatabase query) $ \reader -> do
        point <- readNewestPoint reader
        keys <- readAssetsOfPolicy reader policy
        let newest =
                Map.toList . Map.fromListWith max $
                    [ ((atkPolicy k, atkName k), (atkSlot k, atkTx k))
                    | k <- keys
                    ]
        rows <- fmap concat . forM newest $ \((p, n), (_, txId)) -> do
            let asset = AssetId p n
                label = hex p <> "." <> hex n
            fetched <- fetchTransaction reader node txId
            case fetched of
                Left refusal -> pure [[label, "start", "refused " <> show refusal]]
                Right tx ->
                    case [ ix | (ix, o) <- zip [0 ..] (tfOutputs (ftxFact tx)), asset `elem` ofAssets o
                         ] of
                        [] -> pure [[label, "start", "no output carries the asset"]]
                        ix : _ -> do
                            let start = OutputRef txId ix
                            walk <- walkLineage reader node start
                            back <- checkpointReadback reader node start
                            pure
                                [
                                    [ label
                                    , "walk"
                                    , outcomeText (lwOutcome walk)
                                    , show (length (lwLinks walk))
                                    , show (lwBytes walk)
                                    , show (lwSeconds walk)
                                    ]
                                ,
                                    [ label
                                    , "readback"
                                    , either show (const "ok") back
                                    , either (const "") (show . rbOutputBytes) back
                                    , either (const "") (show . rbTxBytes) back
                                    , either (const "") (show . rbSeconds) back
                                    ]
                                ]
        replay <- replayLineageSet reader node policy
        writeFile (loOutput options) . unlines $
            "asset\tkind\toutcome\tlinks_or_output_bytes\tbytes\tseconds"
                : map (intercalate "\t") rows
                    <> [ intercalate
                            "\t"
                            [ "policy"
                            , "replay"
                            , if rsComplete replay then "complete" else "incomplete"
                            , show (rsTransactions replay)
                            , show (rsBytes replay)
                            , show (rsSeconds replay)
                            ]
                       ]
        printJson $
            Aeson.object
                [ "network" .= networkName (qoNetwork query)
                , "chain_point" .= (pointJson <$> point)
                , "policy" .= loPolicy options
                , "assets" .= length newest
                , "replay_complete" .= rsComplete replay
                , "replay_issues" .= length (rsIssues replay)
                ]
  where
    query = loQuery options
    node = nodeOf (qoNetwork query)
    outcomeText ReachedMint = "mint"
    outcomeText (Broken broken) = "broken: " <> show broken
