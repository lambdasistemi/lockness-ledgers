{- |
Module      : Test.ScanSpec
Description : The archive database against what the blocks say
License     : Apache-2.0
-}
module Test.ScanSpec (spec) where

import Control.Exception (Exception, throwIO, try)
import Control.Monad (forM_)
import Control.Monad.IO.Class (liftIO)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.List (isInfixOf, sort, sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing)
import Data.Set qualified as Set
import Data.Word (Word64)
import Database.KV.Transaction (insert, query)
import Lockness.Ledgers.Archive.Columns
import Lockness.Ledgers.Archive.Scan
import Lockness.Ledgers.Archive.Stream
import Lockness.Ledgers.Archive.Types
import System.Directory (createDirectory)
import System.FilePath ((</>))
import Test.Archive
import Test.Fixtures
import Test.Hspec
import Test.Independent

run :: [String]
run =
    ["babbage-run-1", "babbage-run-2", "babbage-run-3", "babbage-run-4"]

data Abort = Abort deriving stock (Eq, Show)

instance Exception Abort

txOf :: ExpectedTx -> TxId
txOf = TxId . etId

consumed :: ExpectedTx -> [(ByteString, Word64)]
consumed t = if etValid t then etInputs t else etCollateralInputs t

created :: ExpectedTx -> [ExpectedOutput]
created t
    | etValid t = etOutputs t
    | otherwise = maybe [] pure (etCollateralReturn t)

-- | Filters that track the busiest address of the transactions.
busyFilters :: [ExpectedTx] -> ArchiveFilters
busyFilters txs =
    ArchiveFilters Set.empty (Set.singleton busiest)
  where
    addresses = [eoAddress o | t <- txs, o <- created t]
    busiest =
        snd (maximum [(length (filter (== a) addresses), a) | a <- addresses])

ref :: (ByteString, Word64) -> OutputRef
ref (tx, ix) = OutputRef (TxId tx) (fromIntegral ix)

slotOf :: Recorded -> Word64
slotOf = bpSlot . rcPoint

{- | Filters taken from the transactions themselves: the first policy
that appears in an output, the address of an output a later transaction
spends and the address of the last transaction'''s first output; and, by an
independent replay of the transactions, those the filters must copy.
-}
filterFor :: [ExpectedTx] -> (ArchiveFilters, [TxId])
filterFor txs = (ArchiveFilters (Set.singleton policy) addresses, wanted)
  where
    outputsOf t = zip [0 :: Word64 ..] (created t)
    table =
        Map.fromList
            [ (ref (etId t, ix), eoAddress o)
            | t <- txs
            , (ix, o) <- outputsOf t
            ]
    rarest :: (Ord a) => [a] -> a
    rarest xs = snd (minimum [(length (filter (== x) xs), x) | x <- xs])
    policy = rarest [p | t <- txs, o <- created t, (p, _) <- eoAssets o]
    spentAddress =
        rarest
            [a | t <- txs, i <- consumed t, Just a <- [Map.lookup (ref i) table]]
    createdAddress = rarest (concat [eoAddress <$> created t | t <- txs])
    addresses = Set.fromList [spentAddress, createdAddress]
    wanted = go Map.empty txs
    go _ [] = []
    go live (t : rest) =
        let spentLive = [r | i <- consumed t, let r = ref i, Map.member r live]
            atAddress =
                [ (ref (etId t, ix), eoAddress o)
                | (ix, o) <- outputsOf t
                , eoAddress o `Set.member` addresses
                ]
            touchesPolicy =
                any (any ((== policy) . fst) . eoAssets) (created t)
                    || (etValid t && any (\(p, _, _) -> p == policy) (etMint t))
            keep = touchesPolicy || not (null atAddress) || not (null spentLive)
            live' =
                Map.union (Map.fromList atAddress) (foldr Map.delete live spentLive)
         in [txOf t | keep] <> go live' rest

spec :: Spec
spec = describe "the archive database" $ do
    runFixtures <- runIO (mapM fixture run)
    records <- runIO recorded
    invalid <- runIO (fixture "babbage-invalid")
    minted <- runIO (fixture "babbage-mint-three")

    let located fx = records Map.! fxName fx
        txsOf fx = exTxs (expectedOf fx)
        group = minted : runFixtures
        chosen = filterFor (concatMap txsOf group)
        filtersOfRun = busyFilters (concatMap txsOf runFixtures)

    describe "index-complete-for-range" $ do
        it
            "holds one index entry per transaction of every block, pointing at its block"
            $ withTempArchive noFilters
            $ \handle _ -> do
                applyBlocks handle False runFixtures
                rows <- ahRead handle (entries TxIndexCol)
                let expected =
                        [ ( txOf t
                          , TxLocation (slotOf r) (bpHash (rcPoint r)) position (etValid t)
                          )
                        | fx <- runFixtures
                        , let r = located fx
                        , (position, t) <- zip [0 ..] (txsOf fx)
                        ]
                sortOn fst rows `shouldBe` sortOn fst expected
                length rows `shouldSatisfy` (> 100)
        it
            "holds one block row per block with its transaction count and predecessor"
            $ withTempArchive noFilters
            $ \handle _ -> do
                applyBlocks handle False runFixtures
                rows <- ahRead handle (entries BlocksCol)
                rows
                    `shouldBe` [ ( slotOf r
                                 , BlockRow
                                    (bpHash (rcPoint r))
                                    (rcPredecessor r)
                                    (fromIntegral (length (txsOf fx)))
                                    (Just (SideLengths 0 0))
                                 )
                               | fx <- runFixtures
                               , let r = located fx
                               ]
        it "records a transaction whose scripts failed as invalid" $
            withTempArchive noFilters $ \handle _ -> do
                applyBlocks handle False [invalid]
                rows <- ahRead handle (entries TxIndexCol)
                [tlValid l | (_, l) <- rows] `shouldBe` map etValid (txsOf invalid)
                all etValid (txsOf invalid) `shouldBe` False

    describe "spent-by-consistent" $ do
        it
            "maps every consumed output to its spending transaction and nothing else"
            $ withTempArchive noFilters
            $ \handle _ -> do
                applyBlocks handle False (runFixtures <> [invalid])
                rows <- ahRead handle (entries SpentByCol)
                let expected =
                        [ (ref input, txOf t)
                        | fx <- runFixtures <> [invalid]
                        , t <- txsOf fx
                        , input <- consumed t
                        ]
                Map.fromList rows `shouldBe` Map.fromList expected
                length rows `shouldBe` length expected
        it
            "keeps reference inputs live and, for an invalid transaction, consumes the collateral only"
            $ withTempArchive noFilters
            $ \handle _ -> do
                applyBlocks handle False [invalid, minted]
                let bad = [t | t <- txsOf invalid, not (etValid t)]
                    withReference =
                        [ t | fx <- [invalid, minted], t <- txsOf fx, not (null (etReferenceInputs t))
                        ]
                bad `shouldSatisfy` (not . null)
                forM_ bad $ \t -> do
                    forM_ (etInputs t) $ \input ->
                        if input `elem` etCollateralInputs t
                            then pure ()
                            else
                                ahRead handle (query SpentByCol (ref input))
                                    >>= (`shouldNotBe` Just (txOf t))
                    forM_ (etCollateralInputs t) $ \input ->
                        ahRead handle (query SpentByCol (ref input))
                            >>= (`shouldBe` Just (txOf t))
                forM_ withReference $ \t ->
                    forM_ (etReferenceInputs t) $ \input ->
                        ahRead handle (query SpentByCol (ref input))
                            >>= (`shouldNotBe` Just (txOf t))

    describe "the sizes of the archive"
        $ it
            "counts every entry of every column, and the bytes of their keys and values"
        $ withTempDirectory
        $ \dir -> do
            withArchiveHandle (dir </> "db") noFilters 2160 $ \handle ->
                applyBlocks handle True runFixtures
            sizes <- archiveSizes (dir </> "db")
            let column name = [c | c <- asColumns sizes, csName c == name] !! 0
                allTxs = concatMap txsOf runFixtures
                spentCount = sum [length (consumed t) | t <- allTxs]
            csEntries (column "tx_index") `shouldBe` fromIntegral (length allTxs)
            csKeyBytes (column "tx_index")
                `shouldBe` 32 * fromIntegral (length allTxs)
            csEntries (column "blocks") `shouldBe` 4
            csKeyBytes (column "blocks") `shouldBe` 32
            csEntries (column "spent_by") `shouldBe` fromIntegral spentCount
            csKeyBytes (column "spent_by") `shouldBe` 36 * fromIntegral spentCount
            csValueBytes (column "spent_by")
                `shouldBe` 32 * fromIntegral spentCount
            csEntries (column "rollback") `shouldBe` 4
            csEntries (column "filtered") `shouldBe` 0
            asNewest sizes `shouldBe` Just (rcPoint (located (runFixtures !! 3)))
    describe "asset transactions"
        $ it
            "files a transaction under every asset in its outputs and, when valid, its mint field"
        $ withTempArchive noFilters
        $ \handle _ -> do
            applyBlocks handle False [minted, invalid]
            rows <- ahRead handle (entries AssetTxsCol)
            let expected =
                    Set.fromList
                        [ AssetTxKey policy name (slotOf (located fx)) (txOf t)
                        | fx <- [minted, invalid]
                        , t <- txsOf fx
                        , (policy, name) <-
                            Set.toList . Set.fromList $
                                concatMap eoAssets (created t)
                                    <> [(p, n) | etValid t, (p, n, _) <- etMint t]
                        ]
            Set.fromList (map fst rows) `shouldBe` expected
            Set.size expected `shouldSatisfy` (> 10)

    describe "filtered-copy-subset" $ do
        it
            "copies the transactions that touch the policy or an address, bytes as in the block"
            $ withTempArchive (fst chosen)
            $ \handle _ -> do
                applyBlocks handle False group
                rows <- ahRead handle (entries FilteredCol)
                let wanted = snd chosen
                    bytesOf =
                        Map.fromList
                            [ (txOf t, (etValid t, etBytes t))
                            | fx <- group
                            , t <- txsOf fx
                            ]
                Set.fromList (map fst rows) `shouldBe` Set.fromList wanted
                Set.size (Set.fromList wanted) `shouldSatisfy` (> 2)
                Set.size (Set.fromList wanted)
                    `shouldSatisfy` (< length (concatMap txsOf group))
                forM_ rows $ \(txId, FilteredTx valid bytes) ->
                    Just (valid, bytes) `shouldBe` Map.lookup txId bytesOf
        it "copies only transactions the index holds" $
            withTempArchive (fst chosen) $ \handle _ -> do
                applyBlocks handle False group
                copied <- map fst <$> ahRead handle (entries FilteredCol)
                indexed <-
                    Set.fromList . map fst <$> ahRead handle (entries TxIndexCol)
                copied `shouldSatisfy` (not . null)
                forM_ copied $ \txId -> txId `shouldSatisfy` (`Set.member` indexed)

    describe "rollback-clean" $ do
        it "leaves no entry above the slot it rolled back to, in any column" $
            withTempArchive filtersOfRun $ \handle _ -> do
                applyBlocks handle True runFixtures
                let target = slotOf (located (runFixtures !! 1))
                ahRollback handle target
                tx <- ahRead handle (entries TxIndexCol)
                blocks <- ahRead handle (entries BlocksCol)
                assets <- ahRead handle (entries AssetTxsCol)
                spent <- ahRead handle (entries SpentByCol)
                copied <- ahRead handle (entries FilteredCol)
                map (tlSlot . snd) tx `shouldSatisfy` all (<= target)
                map fst blocks `shouldSatisfy` all (<= target)
                map (atkSlot . fst) assets `shouldSatisfy` all (<= target)
                let removed = concatMap txsOf (drop 2 runFixtures)
                forM_ removed $ \t -> do
                    lookup (txOf t) tx `shouldSatisfy` isNothing
                    lookup (txOf t) copied `shouldSatisfy` isNothing
                    forM_ (consumed t) $ \input ->
                        lookup (ref input) spent `shouldNotBe` Just (txOf t)
                length tx `shouldBe` length (concatMap txsOf (take 2 runFixtures))
        it
            "equals the state of a database that never saw the blocks it displaced"
            $ withTempArchive filtersOfRun
            $ \rolled _ ->
                withTempArchive filtersOfRun $ \fresh _ -> do
                    applyBlocks rolled True (take 3 runFixtures)
                    ahRollback rolled (slotOf (located (runFixtures !! 0)))
                    applyBlocks rolled True [runFixtures !! 3]
                    records' <- recorded
                    ahApply
                        fresh
                        True
                        (factsOf (runFixtures !! 0))
                        (rcPredecessor (records' Map.! (run !! 0)))
                        (SideLengths 0 0)
                    ahApply
                        fresh
                        True
                        (factsOf (runFixtures !! 3))
                        (rcPredecessor (records' Map.! (run !! 3)))
                        (SideLengths 0 0)
                    got <- dumpColumns rolled
                    want <- dumpColumns fresh
                    concat got `shouldSatisfy` (not . null)
                    forM_ (zip got want) $ \(g, w) -> unlines g `sameLines` unlines w
        it
            "restores an output tracked at a configured address when its spender is rolled back"
            $ withTempArchive filtersOfRun
            $ \handle _ -> do
                applyBlocks handle True runFixtures
                liveBefore <- ahRead handle (entries LiveCol)
                let target = slotOf (located (runFixtures !! 0))
                ahRollback handle target
                liveAfter <- ahRead handle (entries LiveCol)
                withTempArchive filtersOfRun $ \first _ -> do
                    applyBlocks first True (take 1 runFixtures)
                    entries1 <- ahRead first (entries LiveCol)
                    sort liveAfter `shouldBe` sort entries1
                applyBlocks' handle (drop 1 runFixtures)
                again <- ahRead handle (entries LiveCol)
                sort again `shouldBe` sort liveBefore
                liveBefore `shouldSatisfy` (not . null)
        it "refuses to roll back blocks applied without rollback support" $
            withTempArchive noFilters $ \handle _ -> do
                applyBlocks handle False (take 2 runFixtures)
                r <- try (ahRollback handle (slotOf (located (runFixtures !! 0))))
                r `shouldSatisfy` either (\(_ :: IOError) -> True) (const False)

    describe "restart after interruption" $ do
        it "resumes from the newest applied block" $
            withTempDirectory $ \dir -> do
                withArchiveHandle (dir </> "db") noFilters 2160 $ \handle ->
                    applyBlocks handle False (take 2 runFixtures)
                withArchiveHandle (dir </> "db") noFilters 2160 $ \handle -> do
                    points <- ahRead handle (resumePoints 2160)
                    take 2 points
                        `shouldBe` reverse (map (rcPoint . located) (take 2 runFixtures))
        it "never advances over a block whose transaction did not commit" $
            withTempDirectory $ \dir -> do
                withArchiveHandle (dir </> "db") noFilters 2160 $ \handle -> do
                    applyBlocks handle False (take 2 runFixtures)
                    let third = runFixtures !! 2
                    r <-
                        try
                            ( ahRead handle $ do
                                _ <-
                                    followBlockFacts
                                        noFilters
                                        (factsOf third)
                                        (rcPredecessor (located third))
                                        (SideLengths 0 0)
                                liftIO (throwIO Abort) :: ArchiveTx cf op ()
                            )
                    (r :: Either Abort ()) `shouldBe` Left Abort
                withArchiveHandle (dir </> "db") noFilters 2160 $ \handle -> do
                    points <- ahRead handle (resumePoints 2160)
                    take 1 points `shouldBe` [rcPoint (located (runFixtures !! 1))]
                    rows <- ahRead handle (entries TxIndexCol)
                    length rows
                        `shouldBe` length (concatMap txsOf (take 2 runFixtures))
                    applyBlocks' handle (drop 2 runFixtures)
                    indexed <- ahRead handle (entries TxIndexCol)
                    length indexed `shouldBe` length (concatMap txsOf runFixtures)
        it
            "offers the newest blocks of the rollback coverage one after the other"
            $ withTempArchive noFilters
            $ \handle _ -> do
                applyBlocks handle True runFixtures
                points <- ahRead handle (resumePoints 3)
                points
                    `shouldBe` reverse (map (rcPoint . located) (drop 1 runFixtures))
        it
            "refuses an intersection below what the rollback log covers, and accepts the oldest it covers"
            $ withTempDirectory
            $ \dir ->
                withArchiveHandle (dir </> "db") noFilters 2 $ \handle -> do
                    applyBlocks handle True runFixtures
                    let below = case rcPredecessor (located (runFixtures !! 0)) of
                            After p -> bpSlot p
                            AtOrigin -> 0
                    checkIntersection handle (slotOf (located (runFixtures !! 0)))
                    checkIntersection handle (slotOf (located (runFixtures !! 3)))
                    r <- try (checkIntersection handle below)
                    r
                        `shouldSatisfy` either
                            (\e -> "rollback" `isInfixOf` show (e :: IOError))
                            (const False)
        it
            "reads a database written before the side-file sizes were recorded but does not resume it"
            $ withTempDirectory
            $ \dir ->
                withArchiveHandle (dir </> "db") noFilters 2160 $ \handle -> do
                    applyBlocks handle False (take 1 runFixtures)
                    let slot = slotOf (located (runFixtures !! 0))
                        old =
                            BlockRow
                                (bpHash (rcPoint (located (runFixtures !! 0))))
                                (rcPredecessor (located (runFixtures !! 0)))
                                1
                                Nothing
                    ahRead handle (insert BlocksCol slot old)
                    ahRead handle (query BlocksCol slot) `shouldReturn` Just old
                    r <- try (reconcileStreams handle dir)
                    r
                        `shouldSatisfy` either
                            (\e -> "can be read but not resumed" `isInfixOf` show (e :: IOError))
                            (const False)
        forM_ [0, 1] $ \committed ->
            it
                ( "restores the side files to exactly the committed length after a torn write, with "
                    <> show committed
                    <> " blocks committed"
                )
                $ withTempDirectory
                $ \dir -> do
                    let both path =
                            (,)
                                <$> BS.readFile (changeStreamPath path)
                                <*> BS.readFile (statsPath path)
                        written n path = do
                            streams <- openStreams path 0
                            forM_ (take n runFixtures) (appendBlock streams . factsOf)
                            closeStreams streams
                        same (gotChange, gotStats) (wantChange, wantStats) = do
                            BC.unpack gotChange `sameLines` BC.unpack wantChange
                            BC.unpack gotStats `sameLines` BC.unpack wantStats
                    createDirectory (dir </> "scratch")
                    written (committed + 1) (dir </> "scratch")
                    (allChange, allStats) <- both (dir </> "scratch")
                    createDirectory (dir </> "before")
                    written committed (dir </> "before")
                    (beforeChange, beforeStats) <- both (dir </> "before")
                    let nextChange = BS.drop (BS.length beforeChange) allChange
                        nextStats = BS.drop (BS.length beforeStats) allStats
                        cuts =
                            [ 0
                            , 1
                            , 2
                            , BS.length nextStats `div` 2
                            , BS.length nextStats - 1
                            , BS.length nextStats
                            ]
                    forM_ (zip [0 :: Int ..] cuts) $ \(index, cut) -> do
                        let attempt = dir </> ("attempt-" <> show index)
                            files = attempt </> "files"
                        createDirectory attempt
                        createDirectory files
                        -- the committed blocks reach the files and the database
                        withArchiveHandle (attempt </> "db") noFilters 2160 $ \handle -> do
                            streams <- openStreams files 0
                            forM_ (take committed runFixtures) $ \fx -> do
                                sides <- appendBlock streams (factsOf fx)
                                applyWithSides handle fx sides
                            closeStreams streams
                        -- the next block is cut short in the files, or written whole and not committed
                        BS.appendFile (changeStreamPath files) (BS.take cut nextChange)
                        BS.appendFile (statsPath files) (BS.take cut nextStats)
                        withArchiveHandle (attempt </> "db") noFilters 2160 $ \handle -> do
                            reconcileStreams handle files
                            both files >>= (`same` (beforeChange, beforeStats))
                            -- the retry writes the block once
                            streams <- openStreams files 0
                            sides <- appendBlock streams (factsOf (runFixtures !! committed))
                            closeStreams streams
                            applyWithSides handle (runFixtures !! committed) sides
                            both files >>= (`same` (allChange, allStats))
  where
    applyBlocks' handle = applyBlocks handle True
