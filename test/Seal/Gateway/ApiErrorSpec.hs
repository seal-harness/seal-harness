{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiErrorSpec (spec) where

import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Char (isAsciiLower)
import Data.List (nub)
import Data.Text qualified as T
import Network.HTTP.Types
import Test.Hspec
import Test.QuickCheck (elements, forAll, property)

import Seal.Gateway.ApiError

spec :: Spec
spec = describe "Seal.Gateway.ApiError" $ do
  it "derives a code from an error's HTTP status" $
    map codeForStatus [status400, status401, status403, status404, status409, status422, status500, status501, status503]
      `shouldBe` [ ErrBadRequest, ErrUnauthenticated, ErrForbidden, ErrNotFound, ErrConflict
                 , ErrBadRequest, ErrInternal, ErrNotImplemented, ErrInternal ]

  it "writes an error body with the message and the code" $
    A.toJSON (apiErrorJson ErrNotFound "x")
      `shouldBe` A.object ["error" A..= ("x" :: T.Text), "code" A..= ("not_found" :: T.Text)]

  it "gives every code a distinct word" $ do
    let words' = map apiErrorCodeText allApiErrorCodes
    nub words' `shouldBe` words'

  it "spells every code in lowercase, and reads it back as the same code" $
    property $ forAll (elements allApiErrorCodes) $ \c ->
      let w = apiErrorCodeText c
      in not (T.null w) && T.all (\ch -> isAsciiLower ch || ch == '_') w
           && A.decode (A.encode c) == Just c

  it "lists every code in test/golden/gateway/error-codes.json" $ do
    golden <- BL.readFile "test/golden/gateway/error-codes.json"
    A.decode golden `shouldBe` Just (map apiErrorCodeText allApiErrorCodes)
