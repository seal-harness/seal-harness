{-# LANGUAGE OverloadedStrings #-}
module Seal.Command.Call
  ( callCommandSpec
  , CallDispatcher
  , renderOpResult
  , renderDispatchError
  ) where

import Data.Aeson (Value, eitherDecode')
import Data.Aeson qualified as Aeson
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Options.Applicative

import Seal.Channel.Caps (ChannelCaps (..))
import Seal.Command.Spec
  ( Availability (..), CommandAction (..), CommandGroup (..), commandAction
  , CommandName (..), CommandSpec (..) )
import Seal.Core.Types (OpName (..))
import Seal.ISA.Dispatch (DispatchError (..))
import Seal.ISA.Opcode (OpResult (..))
import Seal.Providers.Class (ToolResultPart (..))

type CallDispatcher = OpName -> Value -> IO (Either DispatchError OpResult)

callCommandSpec :: CallDispatcher -> CommandSpec
callCommandSpec dispatcher = CommandSpec
  { csName         = CommandName "call"
  , csAliases      = []
  , csGroup        = GroupTools
  , csSynopsis     = "Invoke an ISA opcode directly with JSON args"
  , csParserInfo   = callParserInfo dispatcher
  , csAvailability = InteractiveOnly
  }

callParserInfo :: CallDispatcher -> ParserInfo CommandAction
callParserInfo dispatcher =
  info (callParser dispatcher <**> helper)
    (  progDesc "Invoke an ISA opcode directly (bypassing the LLM)"
    <> header   "call — directly dispatch an opcode with JSON args"
    )

callParser :: CallDispatcher -> Parser CommandAction
callParser dispatcher = callCmd dispatcher
  <$> opNameArg
  <*> jsonArg

callCmd :: CallDispatcher -> Text -> Maybe Text -> CommandAction
callCmd dispatcher opNameText mJson = commandAction $ \caps -> do
  ccSend caps (echoLine opNameText mJson)
  case mkOpNameText opNameText of
    Left err -> ccSend caps ("invalid opcode name: " <> err)
    Right opName ->
      case mJson of
        Nothing -> run dispatcher caps opName (Aeson.object [])
        Just raw ->
          case eitherDecode' (BL.fromStrict (TE.encodeUtf8 raw)) of
            Left err   -> ccSend caps
              ( "invalid JSON: " <> T.pack err
                <> "\nThe JSON arg must be a complete JSON value (object, array, or string)."
                <> "\nFor a bare token like a name, wrap it as a JSON object, e.g.:"
                <> "\n  /call " <> opNameText <> " {\"name\":\"" <> raw <> "\"}" )
            Right val  -> run dispatcher caps opName val

echoLine :: Text -> Maybe Text -> Text
echoLine op mJson = "$ /call " <> op <> maybe "" (" " <>) mJson

mkOpNameText :: Text -> Either Text OpName
mkOpNameText t
  | T.null t            = Left "opcode name is empty"
  | T.any (== '\0') t   = Left "opcode name contains NUL"
  | otherwise           = Right (OpName t)

run :: CallDispatcher -> ChannelCaps -> OpName -> Value -> IO ()
run dispatcher caps opName val = do
  res <- dispatcher opName val
  case res of
    Left e -> ccSend caps (renderDispatchError e)
    Right r -> mapM_ (ccSend caps) (renderOpResult r)

renderDispatchError :: DispatchError -> Text
renderDispatchError = \case
  OpNotFound (OpName n) -> "opcode not found: " <> n
  Denied why            -> "denied: " <> why
  ExecFailed why         -> "exec failed: " <> why

renderOpResult :: OpResult -> [Text]
renderOpResult r =
  let prefix = if orIsError r then "[error] " else ""
      body = case orParts r of
        [] -> [prefix <> "(no output)"]
        xs -> [ prefix <> t | TrpText t <- xs ]
  in if null body then [prefix <> "(no output)"] else body

opNameArg :: Parser Text
opNameArg = T.pack <$> strArgument
  ( metavar "OP"
  <> help "Opcode name (e.g. SHELL_EXEC, FILE_READ, BIN_EXEC)" )

jsonArg :: Parser (Maybe Text)
jsonArg = optional (T.pack <$> strArgument
  ( metavar "JSON"
  <> help "Opcode input as a JSON object (default: {})" ))
