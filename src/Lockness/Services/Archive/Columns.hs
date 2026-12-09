{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE RankNTypes #-}

{- |
Module      : Lockness.Services.Archive.Columns
Description : Column families and byte codecs of the archive database
License     : Apache-2.0

The database of the scanner, as typed columns over @kv-transactions@:

* 'TxIndexCol': transaction id to where the block carries it;
* 'BlocksCol': slot to block hash, predecessor and transaction count;
* 'SpentByCol': output reference to the spending transaction id;
* 'AssetTxsCol': asset, slot and transaction id, empty value;
* 'FilteredCol': transaction id to the transaction as the block
  carries it;
* 'LiveCol': outputs at the configured addresses, still unspent;
* 'RollbackCol': the engine's log of inverses, keyed by slot.

Keys that order by slot carry it big-endian, so byte order is chain
order.
-}
module Lockness.Services.Archive.Columns
    ( -- * Columns
      Cols (..)
    , ArchiveTx
    , archiveCodecs
    , archiveFamilies
    , withArchive
    , withArchiveMeta
    , ColumnSize (..)
    , ArchiveSizes (..)
    , archiveSizes
    , Meta (..)

      -- * Rows
    , TxLocation (..)
    , BlockRow (..)
    , FilteredTx (..)
    , AssetTxKey (..)
    , Inverse (..)

      -- * Byte codecs
    , encodeAssetTxKey
    , decodeAssetTxKey
    , assetPrefix
    , encodeBlockRow
    , decodeBlockRow
    , encodeInverse
    , decodeInverse
    ) where

import ChainFollower.Rollbacks.Column (RollbackKV)
import ChainFollower.Rollbacks.Types (RollbackPoint (..))
import Control.Lens (Prism', preview, prism', review)
import Control.Monad (forM_, replicateM)
import Data.Binary.Get
    ( Get
    , getByteString
    , getWord32be
    , getWord64be
    , getWord8
    , isEmpty
    , runGetOrFail
    )
import Data.Binary.Put
    ( Put
    , putByteString
    , putWord32be
    , putWord64be
    , putWord8
    , runPut
    )
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Default.Class (def)
import Data.Dependent.Map (DMap)
import Data.Dependent.Sum (DSum ((:=>)))
import Data.GADT.Compare
    ( GCompare (..)
    , GEq (..)
    , GOrdering (..)
    )
import Data.Type.Equality ((:~:) (Refl))
import Data.Word (Word32, Word64)
import Database.KV.Cursor
    ( Cursor
    , Entry (..)
    , firstEntry
    , lastEntry
    , nextEntry
    )
import Database.KV.Database (mkColumns)
import Database.KV.RocksDB (mkRocksDBDatabase)
import Database.KV.Transaction
    ( Codecs (..)
    , KV
    , RunTransaction (..)
    , Transaction
    , fromPairList
    , iterating
    , newRunTransaction
    )
import Database.RocksDB (Config (..), withDBCF)
import Database.RocksDB qualified as RocksDB
import Lockness.Services.Archive.Types
    ( BlockPoint (..)
    , OutputRef (..)
    , Predecessor (..)
    , SideLengths (..)
    , TxId (..)
    )

-- | A transaction of the archive database.
type ArchiveTx cf op = Transaction IO cf Cols op

-- | Where a block carries a transaction.
data TxLocation = TxLocation
    { tlSlot :: Word64
    , tlBlockHash :: ByteString
    , tlPosition :: Word32
    , tlValid :: Bool
    }
    deriving stock (Eq, Show)

-- | One applied block.
data BlockRow = BlockRow
    { brHash :: ByteString
    , brPredecessor :: Predecessor
    , brTxCount :: Word32
    , brSides :: Maybe SideLengths
    -- ^ The sizes of the side files once this block was written; nothing for
    -- a row written before the sizes were recorded.
    }
    deriving stock (Eq, Show)

-- | A transaction of the filtered copy.
data FilteredTx = FilteredTx
    { ftValid :: Bool
    , ftBytes :: ByteString
    }
    deriving stock (Eq, Show)

-- | The key of a transaction moving an asset.
data AssetTxKey = AssetTxKey
    { atkPolicy :: ByteString
    , atkName :: ByteString
    , atkSlot :: Word64
    , atkTx :: TxId
    }
    deriving stock (Eq, Ord, Show)

{- | What undoes one block: the keys it added and the values it
displaced. The engine stores it and replays it on rollback.
-}
data Inverse = Inverse
    { invTxIndex :: [TxId]
    , invBlocks :: [Word64]
    , invSpentBy :: [OutputRef]
    , invAssetTxs :: [AssetTxKey]
    , invFiltered :: [TxId]
    , invLiveCreated :: [OutputRef]
    , invLiveSpent :: [(OutputRef, ByteString)]
    }
    deriving stock (Eq, Show)

instance Semigroup Inverse where
    Inverse a1 b1 c1 d1 e1 f1 g1 <> Inverse a2 b2 c2 d2 e2 f2 g2 =
        Inverse
            (a1 <> a2)
            (b1 <> b2)
            (c1 <> c2)
            (d1 <> d2)
            (e1 <> e2)
            (f1 <> f2)
            (g1 <> g2)

instance Monoid Inverse where
    mempty = Inverse [] [] [] [] [] [] []

-- | The columns of the archive database.
data Cols c where
    TxIndexCol :: Cols (KV TxId TxLocation)
    BlocksCol :: Cols (KV Word64 BlockRow)
    SpentByCol :: Cols (KV OutputRef TxId)
    AssetTxsCol :: Cols (KV AssetTxKey ())
    FilteredCol :: Cols (KV TxId FilteredTx)
    LiveCol :: Cols (KV OutputRef ByteString)
    RollbackCol :: Cols (RollbackKV Word64 Inverse ByteString)

columnIndex :: Cols c -> Int
columnIndex = \case
    TxIndexCol -> 0
    BlocksCol -> 1
    SpentByCol -> 2
    AssetTxsCol -> 3
    FilteredCol -> 4
    LiveCol -> 5
    RollbackCol -> 6

instance GEq Cols where
    geq TxIndexCol TxIndexCol = Just Refl
    geq BlocksCol BlocksCol = Just Refl
    geq SpentByCol SpentByCol = Just Refl
    geq AssetTxsCol AssetTxsCol = Just Refl
    geq FilteredCol FilteredCol = Just Refl
    geq LiveCol LiveCol = Just Refl
    geq RollbackCol RollbackCol = Just Refl
    geq _ _ = Nothing

instance GCompare Cols where
    gcompare TxIndexCol TxIndexCol = GEQ
    gcompare BlocksCol BlocksCol = GEQ
    gcompare SpentByCol SpentByCol = GEQ
    gcompare AssetTxsCol AssetTxsCol = GEQ
    gcompare FilteredCol FilteredCol = GEQ
    gcompare LiveCol LiveCol = GEQ
    gcompare RollbackCol RollbackCol = GEQ
    gcompare a b
        | columnIndex a < columnIndex b = GLT
        | otherwise = GGT

{- | The column families, in the order of the columns: the pairing of
names and typed columns relies on it.
-}
archiveFamilies :: [(String, Config)]
archiveFamilies =
    [ ("archive.tx_index", def)
    , ("archive.blocks", def)
    , ("archive.spent_by", def)
    , ("archive.asset_txs", def)
    , ("archive.filtered", def)
    , ("archive.live", def)
    , ("archive.rollback", def)
    ]

-- | The codecs of every column.
archiveCodecs :: DMap Cols Codecs
archiveCodecs =
    fromPairList
        [ TxIndexCol :=> Codecs txIdPrism txLocationPrism
        , BlocksCol :=> Codecs slotPrism blockRowPrism
        , SpentByCol :=> Codecs outputRefPrism txIdPrism
        , AssetTxsCol :=> Codecs assetTxKeyPrism unitPrism
        , FilteredCol :=> Codecs txIdPrism filteredPrism
        , LiveCol :=> Codecs outputRefPrism bytesPrism
        , RollbackCol :=> Codecs slotPrism rollbackPointPrism
        ]

-- Codecs ----------------------------------------------------------

{- | Run a decoder that must consume the whole input. A truncated or
over-long row is refused rather than read as a shorter one.
-}
decodeAll :: Get a -> ByteString -> Maybe a
decodeAll get bytes =
    case runGetOrFail get (BL.fromStrict bytes) of
        Right (rest, _, a) | BL.null rest -> Just a
        _ -> Nothing

prismOf :: (a -> Put) -> Get a -> Prism' ByteString a
prismOf put get =
    prism' (BL.toStrict . runPut . put) (decodeAll get)

hashLength :: Int
hashLength = 32

putHash :: ByteString -> Put
putHash h
    | BS.length h == hashLength = putByteString h
    | otherwise = error "putHash: a hash is 32 bytes"

getHash :: Get ByteString
getHash = getByteString hashLength

putTxId :: TxId -> Put
putTxId = putHash . unTxId

getTxId :: Get TxId
getTxId = TxId <$> getHash

putOutputRef :: OutputRef -> Put
putOutputRef (OutputRef tx ix) = putTxId tx >> putWord32be ix

getOutputRef :: Get OutputRef
getOutputRef = OutputRef <$> getTxId <*> getWord32be

putBool :: Bool -> Put
putBool = putWord8 . (\b -> if b then 1 else 0)

getBool :: Get Bool
getBool = do
    b <- getWord8
    case b of
        0 -> pure False
        1 -> pure True
        _ -> fail "a flag is 0 or 1"

putBlob :: ByteString -> Put
putBlob b = putWord32be (fromIntegral (BS.length b)) >> putByteString b

getBlob :: Get ByteString
getBlob = getWord32be >>= getByteString . fromIntegral

putList :: (a -> Put) -> [a] -> Put
putList put xs = do
    putWord32be (fromIntegral (length xs))
    mapM_ put xs

getList :: Get a -> Get [a]
getList get = do
    n <- getWord32be
    replicateM (fromIntegral n) get

txIdPrism :: Prism' ByteString TxId
txIdPrism = prismOf putTxId getTxId

outputRefPrism :: Prism' ByteString OutputRef
outputRefPrism = prismOf putOutputRef getOutputRef

slotPrism :: Prism' ByteString Word64
slotPrism = prismOf putWord64be getWord64be

unitPrism :: Prism' ByteString ()
unitPrism = prism' (const BS.empty) $ \bytes ->
    if BS.null bytes then Just () else Nothing

bytesPrism :: Prism' ByteString ByteString
bytesPrism = prism' id Just

txLocationPrism :: Prism' ByteString TxLocation
txLocationPrism = prismOf put get
  where
    put (TxLocation slot hash position valid) = do
        putWord64be slot
        putHash hash
        putWord32be position
        putBool valid
    get =
        TxLocation
            <$> getWord64be
            <*> getHash
            <*> getWord32be
            <*> getBool

-- | The bytes of a block row.
encodeBlockRow :: BlockRow -> ByteString
encodeBlockRow = review blockRowPrism

-- | Read a block row back; a row without the side-file sizes reads as having none.
decodeBlockRow :: ByteString -> Maybe BlockRow
decodeBlockRow = preview blockRowPrism

blockRowPrism :: Prism' ByteString BlockRow
blockRowPrism = prismOf put get
  where
    put (BlockRow hash predecessor count sides) = do
        putHash hash
        case predecessor of
            AtOrigin -> putWord8 0
            After (BlockPoint slot h) ->
                putWord8 1 >> putWord64be slot >> putHash h
        putWord32be count
        forM_ sides $ \(SideLengths change stats) -> do
            putWord64be change
            putWord64be stats
    get = do
        hash <- getHash
        tag <- getWord8
        predecessor <- case tag of
            0 -> pure AtOrigin
            1 -> After <$> (BlockPoint <$> getWord64be <*> getHash)
            _ -> fail "a predecessor tag is 0 or 1"
        count <- getWord32be
        none <- isEmpty
        sides <-
            if none
                then pure Nothing
                else Just <$> (SideLengths <$> getWord64be <*> getWord64be)
        pure (BlockRow hash predecessor count sides)

filteredPrism :: Prism' ByteString FilteredTx
filteredPrism = prism' encode decode
  where
    encode (FilteredTx valid bytes) =
        BS.cons (if valid then 1 else 0) bytes
    decode bytes = case BS.uncons bytes of
        Just (0, rest) -> Just (FilteredTx False rest)
        Just (1, rest) -> Just (FilteredTx True rest)
        _ -> Nothing

-- | The bytes of an asset key, policy first.
encodeAssetTxKey :: AssetTxKey -> ByteString
encodeAssetTxKey (AssetTxKey policy name slot tx) =
    BL.toStrict . runPut $ do
        putByteString policy
        putWord8 (fromIntegral (BS.length name))
        putByteString name
        putWord64be slot
        putTxId tx

-- | Read an asset key back; refuses bytes that are not one.
decodeAssetTxKey :: ByteString -> Maybe AssetTxKey
decodeAssetTxKey = decodeAll $ do
    policy <- getByteString policyLength
    nameLength <- getWord8
    name <- getByteString (fromIntegral nameLength)
    slot <- getWord64be
    AssetTxKey policy name slot <$> getTxId

-- | The prefix shared by every key of one asset.
assetPrefix :: ByteString -> ByteString -> ByteString
assetPrefix policy name =
    BL.toStrict . runPut $ do
        putByteString policy
        putWord8 (fromIntegral (BS.length name))
        putByteString name

policyLength :: Int
policyLength = 28

assetTxKeyPrism :: Prism' ByteString AssetTxKey
assetTxKeyPrism = prism' encodeAssetTxKey decodeAssetTxKey

-- | The bytes of an inverse.
encodeInverse :: Inverse -> ByteString
encodeInverse inverse = BL.toStrict (runPut (putInverse inverse))

-- | Read an inverse back; refuses bytes that are not one.
decodeInverse :: ByteString -> Maybe Inverse
decodeInverse = decodeAll getInverse

putInverse :: Inverse -> Put
putInverse (Inverse txs blocks spent assets filtered created restored) = do
    putList putTxId txs
    putList putWord64be blocks
    putList putOutputRef spent
    putList (putBlob . encodeAssetTxKey) assets
    putList putTxId filtered
    putList putOutputRef created
    putList
        (\(ref, address) -> putOutputRef ref >> putBlob address)
        restored

getInverse :: Get Inverse
getInverse =
    Inverse
        <$> getList getTxId
        <*> getList getWord64be
        <*> getList getOutputRef
        <*> getList (getBlob >>= maybe (fail "asset key") pure . decodeAssetTxKey)
        <*> getList getTxId
        <*> getList getOutputRef
        <*> getList ((,) <$> getOutputRef <*> getBlob)

rollbackPointPrism
    :: Prism' ByteString (RollbackPoint Inverse ByteString)
rollbackPointPrism = prismOf put get
  where
    put (RollbackPoint inverses meta) = do
        putList (putBlob . encodeInverse) inverses
        case meta of
            Nothing -> putWord8 0
            Just hash -> putWord8 1 >> putHash hash
    get = do
        inverses <-
            getList (getBlob >>= maybe (fail "inverse") pure . decodeInverse)
        tag <- getWord8
        meta <- case tag of
            0 -> pure Nothing
            1 -> Just <$> getHash
            _ -> fail "a meta tag is 0 or 1"
        pure (RollbackPoint inverses meta)

{- | Open the archive database at a path, creating it when it does not
exist, and run an action with the transaction runner over it.
-}
withArchive
    :: FilePath
    -> (forall cf op. RunTransaction IO cf Cols op -> IO a)
    -> IO a
withArchive path action = withArchiveMeta path (\runner _ -> action runner)

{- | What the typed columns do not hold: values kept under a name in the
default column family of the database, outside the block transactions.
-}
data Meta = Meta
    { metaGet :: ByteString -> IO (Maybe ByteString)
    , metaPut :: ByteString -> ByteString -> IO ()
    }

-- | 'withArchive' with access to the named values too.
withArchiveMeta
    :: FilePath
    -> (forall cf op. RunTransaction IO cf Cols op -> Meta -> IO a)
    -> IO a
withArchiveMeta path action =
    withDBCF path def{createIfMissing = True} archiveFamilies $ \db -> do
        runner <-
            newRunTransaction
                ( mkRocksDBDatabase
                    db
                    (mkColumns (RocksDB.columnFamilies db) archiveCodecs)
                )
        action runner (Meta (RocksDB.get db) (RocksDB.put db))

-- | How many entries a column holds and how many bytes their keys and values take.
data ColumnSize = ColumnSize
    { csName :: String
    , csEntries :: Word64
    , csKeyBytes :: Word64
    , csValueBytes :: Word64
    }
    deriving stock (Eq, Show)

-- | The size of every column of an archive and the newest block it holds.
data ArchiveSizes = ArchiveSizes
    { asColumns :: [ColumnSize]
    , asNewest :: Maybe BlockPoint
    }
    deriving stock (Eq, Show)

{- | Measure the columns of the archive at a path by reading every entry.
The bytes are those of the encoded keys and values, before the database
compresses them.
-}
archiveSizes :: FilePath -> IO ArchiveSizes
archiveSizes path =
    withArchive path $ \runner -> runTransaction runner $ do
        columns <-
            sequence
                [ measureColumn "tx_index" TxIndexCol txIdPrism txLocationPrism
                , measureColumn "blocks" BlocksCol slotPrism blockRowPrism
                , measureColumn "spent_by" SpentByCol outputRefPrism txIdPrism
                , measureColumn "asset_txs" AssetTxsCol assetTxKeyPrism unitPrism
                , measureColumn "filtered" FilteredCol txIdPrism filteredPrism
                , measureColumn "live" LiveCol outputRefPrism bytesPrism
                , measureColumn "rollback" RollbackCol slotPrism rollbackPointPrism
                ]
        newest <- iterating BlocksCol lastEntry
        pure
            ArchiveSizes
                { asColumns = columns
                , asNewest =
                    ( \Entry{entryKey = slot, entryValue = row} ->
                        BlockPoint slot (brHash row)
                    )
                        <$> newest
                }

measureColumn
    :: forall k v cf op
     . String
    -> Cols (KV k v)
    -> Prism' ByteString k
    -> Prism' ByteString v
    -> ArchiveTx cf op ColumnSize
measureColumn name column keyCodec valueCodec =
    iterating column (firstEntry >>= go 0 0 0)
  where
    go
        :: Word64
        -> Word64
        -> Word64
        -> Maybe (Entry (KV k v))
        -> Cursor (ArchiveTx cf op) (KV k v) ColumnSize
    go !n !keys !values = \case
        Nothing -> pure (ColumnSize name n keys values)
        Just Entry{entryKey = key, entryValue = value} ->
            nextEntry
                >>= go
                    (n + 1)
                    (keys + size (review keyCodec key))
                    (values + size (review valueCodec value))
    size = fromIntegral . BS.length
