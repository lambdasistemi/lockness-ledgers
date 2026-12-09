{- |
Module      : Test.Mutate
Description : A real block with a length written longer than it needs to be
License     : Apache-2.0

CBOR allows a length to be written with more bytes than the shortest
form needs, and a decoder that keeps the bytes it read keeps them. The
real blocks are canonical; these functions rewrite one head in a real
block the long way, so that a reader that re-encodes instead of slicing
can be told apart from one that slices.
-}
module Test.Mutate
    ( widenedByron
    , widenedByronBody
    , widenedShelleyFamily
    ) where

import Data.Bits (shiftR, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Test.Cbor (Item, arrayItems, byteStringValue)

-- | Replace the n-th element of an array, definite or not.
replaceElement :: Int -> (Item -> Item) -> Item -> Item
replaceElement n f item =
    header <> mconcat (zipWith pick [0 ..] elements) <> footer
  where
    elements = arrayItems item
    indefinite = BS.head item == 0x9f
    header
        | indefinite = BS.pack [0x9f]
        | otherwise =
            BS.take (BS.length item - sum (BS.length <$> elements)) item
    footer = if indefinite then BS.pack [0xff] else BS.empty
    pick i e = if i == n then f e else e

-- | Write the length of an array or a map in one more byte than it needs.
widenHead :: Item -> Item
widenHead item
    | arg < 24 = BS.cons (major .|. 24) (BS.cons arg (BS.tail item))
    | otherwise = error "widenHead: the length is already long"
  where
    first = BS.head item
    major = first .&. 0xe0
    arg = first .&. 0x1f

-- | The wire form of an inner item: a tagged byte string.
wire :: ByteString -> ByteString
wire inner = BS.pack [0xd8, 0x18] <> byteHead <> inner
  where
    n = BS.length inner
    byteHead
        | n < 24 = BS.pack [0x40 .|. fromIntegral n]
        | n < 256 = BS.pack [0x58, fromIntegral n]
        | otherwise =
            BS.pack [0x59, fromIntegral (n `shiftR` 8), fromIntegral (n .&. 0xff)]

-- | Rewrite the block of a wire encoding.
onBlock :: (Item -> Item) -> ByteString -> ByteString
onBlock f bytes = wire (replaceElement 1 f (byteStringValue (BS.drop 2 bytes)))

-- | A Byron block whose first transaction wrapper has a widened length.
widenedByron :: ByteString -> ByteString
widenedByron =
    onBlock
        (replaceElement 1 (replaceElement 0 (replaceElement 0 widenHead)))

-- | A Shelley-family block whose first body and first witness set have widened lengths.
widenedShelleyFamily :: ByteString -> ByteString
widenedShelleyFamily =
    onBlock
        ( replaceElement 1 (replaceElement 0 widenHead)
            . replaceElement 2 (replaceElement 0 widenHead)
        )

-- | A Byron block whose first transaction (the body the identifier is the hash of) has a widened length.
widenedByronBody :: ByteString -> ByteString
widenedByronBody =
    onBlock
        ( replaceElement
            1
            (replaceElement 0 (replaceElement 0 (replaceElement 0 widenHead)))
        )
