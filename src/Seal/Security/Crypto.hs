{-# LANGUAGE OverloadedStrings #-}
module Seal.Security.Crypto
  ( getRandomBytes
  , sha256Hash
  , constantTimeEq
  , generateToken
  , encrypt
  , decrypt
  ) where

import Crypto.Cipher.AES (AES256)
import Crypto.Cipher.Types (ctrCombine, cipherInit, makeIV)
import Crypto.Error (CryptoFailable (..))
import Crypto.Hash (SHA256, hash, Digest)
import Crypto.Random qualified as R
import Data.ByteArray (constEq)
import Data.ByteArray.Encoding (Base (Base16), convertToBase)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Text (Text)
import Data.Text.Encoding qualified as TE

import Seal.Security.Secrets (SecretKey, withSecretKey)

ivLength :: Int
ivLength = 16

getRandomBytes :: Int -> IO ByteString
getRandomBytes = R.getRandomBytes

sha256Hash :: ByteString -> ByteString
sha256Hash bs = BC.pack $ show (hash bs :: Digest SHA256)

constantTimeEq :: ByteString -> ByteString -> Bool
constantTimeEq = constEq

generateToken :: Int -> IO Text
generateToken n = do
  raw <- getRandomBytes n
  pure (TE.decodeUtf8 (convertToBase Base16 raw))

encrypt :: SecretKey -> ByteString -> IO (Either Text ByteString)
encrypt sk plaintext = withSecretKey sk $ \keyBytes ->
  case cipherInit keyBytes :: CryptoFailable AES256 of
    CryptoFailed _      -> pure (Left "key must be 32 bytes for AES-256")
    CryptoPassed cipher -> do
      ivBytes <- getRandomBytes ivLength
      case makeIV ivBytes of
        Nothing -> pure (Left "could not construct a 16-byte IV")
        Just iv -> pure (Right (ivBytes <> ctrCombine cipher iv plaintext))

decrypt :: SecretKey -> ByteString -> Either Text ByteString
decrypt sk blob = withSecretKey sk $ \keyBytes ->
  if BS.length blob < ivLength
    then Left "ciphertext shorter than the IV it must carry"
    else
      let (ivBytes, ciphertext) = BS.splitAt ivLength blob
      in case cipherInit keyBytes :: CryptoFailable AES256 of
           CryptoFailed _      -> Left "key must be 32 bytes for AES-256"
           CryptoPassed cipher ->
             case makeIV ivBytes of
               Nothing -> Left "could not construct a 16-byte IV"
               Just iv -> Right (ctrCombine cipher iv ciphertext)
