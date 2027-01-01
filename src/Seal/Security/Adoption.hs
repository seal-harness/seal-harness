{-# LANGUAGE DeriveGeneric #-}
module Seal.Security.Adoption
  ( ConsentChannel (..)
  , AdoptError (..)
  , AdoptedHarness (..)
  , authorizeAdoption
  ) where

import Data.Text (Text)
import GHC.Generics (Generic)

import Seal.Harness.Id (HarnessId)

data ConsentChannel = CcCli | CcSignal | CcWeb
  deriving stock (Eq, Show)

data AdoptError
  = AeHeadlessNoConsent
  | AeConsentMissing
  | AeAlreadyManaged HarnessId
  deriving stock (Eq, Show)

data AdoptedHarness = AdoptedHarness
  { ahCoord :: Text
  , ahId    :: HarnessId
  } deriving stock (Eq, Show, Generic)

authorizeAdoption :: Maybe ConsentChannel -> Bool -> Either AdoptError ()
authorizeAdoption Nothing _ = Left AeHeadlessNoConsent
authorizeAdoption (Just _) False = Left AeConsentMissing
authorizeAdoption (Just _) True = Right ()