{-# LANGUAGE OverloadedStrings #-}
module Seal.ISA.Ops.Registry
  ( opcodeDescribeOp
  , opcodeListOp
  ) where

import Data.Aeson
  ( Value, encode, object, withObject, (.:), (.=) )
import Data.Aeson.Key (fromText)
import Data.Aeson.Types (parseMaybe)
import Data.ByteString.Lazy.Char8 qualified as BLC
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Core.Types (OpName (..), TrustLevel (..))
import Seal.ISA.Opcode
import Seal.ISA.Registry (Registry, lookupOp, registryToolDefs')
import Seal.Providers.Class (ToolDefinition (..), ToolResultPart (..))

describeText :: Opcode -> Text
describeText op =
  let OpName n = opName op
      d = opDesc op
      inJson  = encode (opInSchema op)
      outJson = encode (opOutSchema op)
  in T.intercalate "\n"
       [ "# " <> n
       , ""
       , d
       , ""
       , "input_schema:"
       , T.pack (BLC.unpack inJson)
       , ""
       , "output_schema:"
       , T.pack (BLC.unpack outJson)
       ]

opcodeDescribeOp :: Registry -> Opcode
opcodeDescribeOp reg = TrustedOpcode
  { toName = OpName "OPCODE_DESCRIBE"
  , toTrust = Trusted
  , toDesc = "Retrieve the full input/output JSON Schema for one opcode by name. Call this before invoking a tool when its input schema was not included inline."
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "name" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("The opcode name (e.g. FILE_READ)." :: Text)
              ]
          ]
      , "required" .= (["name"] :: [Text])
      ]
  , toOutSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "name" .= object ["type" .= ("string" :: Text)]
          , fromText "description" .= object ["type" .= ("string" :: Text)]
          , fromText "input_schema" .= object []
          , fromText "output_schema" .= object []
          ]
      ]
  , toAuthorize = maybe (Left "OPCODE_DESCRIBE requires {name:string}") (const (Right ())) . nameField
  , toBlocking = False
  , toRun = \_ v -> do
      let mName = nameField v
      case mName of
        Nothing -> pure (OpResult [TrpText "missing name"] True (object []))
        Just nm -> case lookupOp reg (OpName nm) of
          Nothing -> pure
            ( OpResult [TrpText ("opcode not found: " <> nm)] True
            (object ["name" .= nm, "found" .= False]) )
          Just op -> do
            let rendered = describeText op
                OpName n = opName op
                recorded = object
                  [ "name" .= n
                  , "found" .= True
                  ]
            pure (OpResult [TrpText rendered] False recorded)
  }

opcodeListOp :: Registry -> Opcode
opcodeListOp reg = TrustedOpcode
  { toName = OpName "OPCODE_LIST"
  , toTrust = Trusted
  , toDesc = "List all registered opcodes with their names and one-line descriptions (no schemas). Use OPCODE_DESCRIBE to fetch a specific opcode's full schema."
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object []
      ]
  , toOutSchema = object
      [ "type" .= ("array" :: Text)
      , "items" .= object
          [ "type" .= ("object" :: Text)
          , "properties" .= object
              [ fromText "name" .= object ["type" .= ("string" :: Text)]
              , fromText "description" .= object ["type" .= ("string" :: Text)]
              ]
          ]
      ]
  , toAuthorize = const (Right ())
  , toBlocking = False
  , toRun = \_ _ -> do
      let defs = registryToolDefs' False reg
          rendered = case defs of
            [] -> "(no opcodes registered)"
            _  -> T.intercalate "\n"
                    [ let OpName n = tdName d in n <> ": " <> tdDescription d
                    | d <- defs
                    ]
          recorded = object
            [ "count" .= length defs
            , "names" .= [ let OpName n = tdName d in n | d <- defs ]
            ]
      pure (OpResult [TrpText rendered] False recorded)
  }

nameField :: Value -> Maybe Text
nameField = parseMaybe (withObject "in" (.: "name"))