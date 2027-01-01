{-# LANGUAGE OverloadedStrings #-}
module Seal.ISA.Registry
  ( Registry
  , mkRegistry
  , lookupOp
  , hideOpcodes
  , registryToolDefs
  , registryToolDefs'
  , stubSchema
  , secretOpNames
  , secretOpcodes
  ) where

import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set

import Seal.Core.Types (OpName (..))
import Seal.Providers.Class (ToolDefinition (..), stubSchema)
import Seal.ISA.Opcode

data Registry = Registry (Map OpName Opcode) [Opcode] (Set OpName)

mkRegistry :: [Opcode] -> Registry
mkRegistry ops =
  let dedup = dedupByName Set.empty ops
        where dedupByName _ [] = []
              dedupByName acc (o : rest)
                | opName o `Set.member` acc = dedupByName acc rest
                | otherwise = o : dedupByName (Set.insert (opName o) acc) rest
  in Registry (Map.fromList [(opName o, o) | o <- dedup]) dedup Set.empty

lookupOp :: Registry -> OpName -> Maybe Opcode
lookupOp (Registry m _ _) n = Map.lookup n m

hideOpcodes :: Set OpName -> Registry -> Registry
hideOpcodes hidden (Registry m order _) = Registry m order hidden

registryToolDefs :: Registry -> [ToolDefinition]
registryToolDefs = registryToolDefs' False

registryToolDefs' :: Bool -> Registry -> [ToolDefinition]
registryToolDefs' useStub (Registry _ order hidden) =
  [ ToolDefinition (opName o) (opDesc o) (if useStub then stubSchema else opInSchema o)
  | o <- order
  , not (opName o `Set.member` hidden)
  ]

secretOpNames :: Registry -> Set OpName
secretOpNames (Registry m _ _) =
  Set.fromList [ opName o | o <- Map.elems m, opName o `Set.member` secretOpcodes ]

secretOpcodes :: Set OpName
secretOpcodes = Set.fromList [ OpName "SECRET_MANAGE" ]
