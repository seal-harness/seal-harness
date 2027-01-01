{-# LANGUAGE OverloadedStrings #-}
module Seal.ISA.Ops.File
  ( fileReadOp
  , fileWriteOp
  , filePatchOp
  ) where

import Control.Applicative ((<|>))
import Data.Aeson (Value, object, withObject, (.:), (.:?), (.=))
import Data.Aeson.Key (fromText)
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as BS
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Read qualified as TR (decimal)

import Seal.Core.Paging (defaultPageParams)
import Seal.Config.Machines (Selectable)
import Seal.ISA.Ops.Machine (machinePropertySchema)
import Seal.Core.Types
import Seal.ISA.Opcode
import Seal.Providers.Class
import Seal.Security.Path
import Seal.Tools.Exec.Types (mkRemotePath)
import Seal.Text.LineFile (lwLines, lwTotal, lwTruncated, lwEnd, lwHasMore, maxReadChars, renderWindow, windowLines)
import Seal.Tools.Exec.UIO

fileReadSchema :: [Selectable] -> Value
fileReadSchema selectable =
  object
    [ "type" .= ("object" :: Text)
    , "properties" .= object
        [ fromText "path" .= object
            [ "type" .= ("string" :: Text)
            , "description" .= ("Path of the file to read. Relative paths resolve against the session workdir; absolute paths are used verbatim." :: Text)
            ]
        , fromText "offset" .= object
            [ "type" .= ("integer" :: Text)
            , "description" .=
                ("0-based line index; the line displayed as N is offset N-1. \
                 \Defaults to 0. Out-of-range or malformed values fall back to 0. \
                 \Use offset+limit to paginate through files exceeding 100K chars." :: Text)
            ]
        , fromText "limit" .= object
            [ "type" .= ("integer" :: Text)
            , "description" .=
                ("Maximum number of lines to return (default 500, max 2000). \
                 \Out-of-range or malformed values fall back to the default." :: Text)
            ]
        , fromText "max_scan_bytes" .= object
            [ "type" .= ("integer" :: Text)
            , "description" .=
                ("Per-call ceiling on the number of bytes scanned from the file, \
                 \clamped to the operator-configured upper bound. Defaults to that \
                 \operator bound. Out-of-range or malformed values fall back to the \
                 \default; values above the operator bound are silently clamped \
                 \down. A smaller value narrows the scan window but never widens \
                 \the memory bound." :: Text)
            ]
        , "machine" .= machinePropertySchema selectable
        ]
    , "required" .= (["path"] :: [Text])
    ]

pathField :: Value -> Maybe Text
pathField = parseMaybe (withObject "in" (.: "path"))

intField :: Text -> Value -> Maybe Int
intField key v =
  case parseMaybe (withObject "in" (.:? fromText key)) v :: Maybe (Maybe Int) of
    Just (Just n) | n >= 0 -> Just n
    Just{}                 -> Nothing
    Nothing                ->
      parseMaybe (withObject "in" (.: fromText key)) v >>= textToInt

textToInt :: Text -> Maybe Int
textToInt t =
  case TR.decimal t of
    Right (n, rest) | T.null rest && n >= 0 -> Just n
    _                                      -> Nothing

offsetField :: Value -> Int
offsetField v = fromMaybe 0 (intField "offset" v)

limitField :: Value -> Maybe Int
limitField = intField "limit"

scanBytesField :: Value -> Maybe Int
scanBytesField v = case intField "max_scan_bytes" v of
  Just n | n >= 1 -> Just n
  _               -> Nothing

fileReadOp :: WorkspaceRoot -> Int -> [Selectable] -> Opcode
fileReadOp _root operatorCeiling selectable = UntrustedOpcode
  { uoName = OpName "FILE_READ"
  , uoDesc = "Read a UTF-8 text file from the workspace or by absolute path."
  , uoInSchema = fileReadSchema selectable
  , uoOutSchema = object []
  , uoAuthorize =
      maybe (Left "FILE_READ requires {path:string}") (const (Right ())) . pathField
  , uoRun = \v -> do
      let rel       = maybe "" T.unpack (pathField v)
          offset    = offsetField v
          mLimit    = limitField v
          scanBytes = clampScanBytes operatorCeiling (scanBytesField v)
      let recorded = object
            [ "path" .= rel
            , "offset" .= offset
            , "limit" .= mLimit
            , "max_scan_bytes" .= scanBytes
            ]
      case mkRemotePath (T.pack rel) of
        Left _ ->
          pure $ OpResult
            [TrpText "FILE_READ: invalid path"]
            True
            recorded
        Right rp -> do
          res <- uioRead rp scanBytes
          case res of
            Left err ->
              pure $ OpResult
                [TrpText (renderUntrustedErr err)]
                True
                recorded
            Right fullWin -> do
              let contentChars = sum (map T.length (lwLines fullWin))
                  isPaginating = offset /= 0 || case mLimit of Just _ -> True; Nothing -> False
              if contentChars > maxReadChars && not isPaginating
                then pure $ OpResult
                  [TrpText (T.pack (charCeilingMsg contentChars maxReadChars))]
                  True
                  recorded
                else do
                  let win = windowLines defaultPageParams offset mLimit (lwLines fullWin)
                      win' = win { lwTotal     = lwTotal fullWin
                                 , lwHasMore   = lwEnd win < lwTotal fullWin
                                              || lwTruncated fullWin
                                 , lwTruncated = lwTruncated fullWin
                                 }
                  pure $ OpResult
                    [TrpText (renderWindow win')]
                    False
                    recorded
  }

charCeilingMsg :: Int -> Int -> String
charCeilingMsg contentChars ceiling' =
  "FILE_READ: file content (" <> show contentChars <> " chars) exceeds the "
    <> show ceiling' <> "-char ceiling; use offset/limit to read it in chunks"

clampScanBytes :: Int -> Maybe Int -> Int
clampScanBytes operatorCeiling mReq =
  case mReq of
    Nothing  -> operatorCeiling
    Just req -> max 1 (min operatorCeiling req)

fileWriteOp :: WorkspaceRoot -> Int -> [Selectable] -> Opcode
fileWriteOp _root operatorWriteCeiling selectable = UntrustedOpcode
  { uoName = OpName "FILE_WRITE"
  , uoDesc = "Write or append to a file (workspace-relative or absolute path, bounded)."
  , uoInSchema = fileWriteSchema selectable
  , uoOutSchema = object []
  , uoAuthorize =
      maybe (Left "FILE_WRITE requires {path:string, content:string}") (const (Right ()))
        . pathField
  , uoRun = \v -> do
      let rel     = maybe "" T.unpack (pathField v)
          content = fromMaybe "" (contentField v)
          mode    = case modeField v of
            Just m | m == "append" -> WMAppend
            _                     -> WMWrite
          byteCount = BS.length (TE.encodeUtf8 content)
          recorded = object
            [ "path" .= rel
            , "mode" .= (case mode of WMAppend -> ("append" :: Text); WMWrite -> "write")
            , "bytes" .= byteCount
            ]
      if byteCount > operatorWriteCeiling
        then pure $ OpResult
          [TrpText ("FILE_WRITE: content (" <> T.pack (show byteCount) <> " bytes) exceeds operator ceiling ("
                    <> T.pack (show operatorWriteCeiling) <> " bytes)")]
          True
          recorded
        else case mkRemotePath (T.pack rel) of
          Left _ ->
            pure $ OpResult
              [TrpText "FILE_WRITE: invalid path"]
              True
              recorded
          Right rp -> do
            res <- uioWrite rp content mode operatorWriteCeiling
            pure $ case res of
              Left err ->
                OpResult
                  [TrpText (renderUntrustedErr err)]
                  True
                  recorded
              Right n ->
                OpResult
                  [TrpText ("wrote " <> T.pack (show n) <> " bytes to " <> T.pack rel)]
                  False
                  recorded
  }

fileWriteSchema :: [Selectable] -> Value
fileWriteSchema selectable =
  object
    [ "type" .= ("object" :: Text)
    , "properties" .= object
        [ fromText "path" .= object
            [ "type" .= ("string" :: Text)
            , "description" .= ("Path of the file to write. Relative paths resolve against the session workdir; absolute paths are used verbatim." :: Text)
            ]
        , fromText "content" .= object
            [ "type" .= ("string" :: Text)
            , "description" .= ("The content to write (bounded by the operator ceiling)." :: Text)
            ]
        , fromText "mode" .= object
            [ "type" .= ("string" :: Text)
            , "description" .= ("\"write\" (default, truncate+create) or \"append\"." :: Text)
            ]
        , "machine" .= machinePropertySchema selectable
        ]
    , "required" .= (["path", "content"] :: [Text])
    ]

contentField :: Value -> Maybe Text
contentField = parseMaybe (withObject "in" (.: "content"))

modeField :: Value -> Maybe Text
modeField v = case parseMaybe (withObject "in" (.:? "mode")) v :: Maybe (Maybe Text) of
  Just (Just m) -> Just m
  _             -> Nothing

filePatchOp :: WorkspaceRoot -> [Selectable] -> Opcode
filePatchOp _root selectable = UntrustedOpcode
  { uoName = OpName "FILE_PATCH"
  , uoDesc = "Apply a unified diff to one file (workspace-relative or absolute). \
             \Input fields are {path: string, patch: string} — the patch field is named \
             \'patch' (not 'diff'). The patch is a standard unified diff as @git diff@ \
             \would emit; both the long hunk header form (@@@ -1,2 +1,2 @@@) and the \
             \short form (@@@ -1 +1 @@@, length 1 implied) are accepted. One file per \
             \call: a patch with more than one @--- @ header is rejected. \
             \Hunks are applied by the system @patch@ tool with fuzz disabled, so a \
             \hunk whose context lines do not match FAILS and leaves the file \
             \untouched — it is never applied at a guessed position. Whitespace-only \
             \differences in context lines are tolerated. Re-read the file and send \
             \exact context if a patch fails."
  , uoInSchema = filePatchSchema selectable
  , uoOutSchema = object []
  , uoAuthorize = \v ->
      case (pathField v, patchField v) of
        (Nothing, _)      -> Left "FILE_PATCH requires {path:string, patch:string}"
        (_, Nothing)      -> Left "FILE_PATCH requires {path:string, patch:string}"
        (_, Just p)
          | T.null p      -> Left "FILE_PATCH requires a non-empty patch"
          | otherwise     -> Right ()
  , uoRun = \v -> do
      let rel   = maybe "" T.unpack (pathField v)
          patch = fromMaybe "" (patchField v)
          recorded = object [ "path" .= rel, "patch_lines" .= length (T.lines patch) ]
      case mkRemotePath (T.pack rel) of
        Left _ -> pure $ OpResult [TrpText "FILE_PATCH: invalid path"] True recorded
        Right rp -> do
          if T.null patch
            then pure $ OpResult
                   [TrpText "FILE_PATCH requires a non-empty patch"] True recorded
            else do
              res <- uioPatch rp patch
              pure $ case res of
                Left err ->
                  OpResult [TrpText ("FILE_PATCH: " <> renderUntrustedErr err)] True recorded
                Right _  ->
                  OpResult [TrpText ("patched " <> T.pack rel)] False recorded
  }

filePatchSchema :: [Selectable] -> Value
filePatchSchema selectable =
  object
    [ "type" .= ("object" :: Text)
    , "properties" .= object
        [ fromText "path" .= object
            [ "type" .= ("string" :: Text)
            , "description" .= ("Path of the file to patch. Relative paths resolve against the session workdir; absolute paths are used verbatim." :: Text)
            ]
        , fromText "patch" .= object
            [ "type" .= ("string" :: Text)
            , "description" .= ("The unified diff to apply, named 'patch' (NOT 'diff'). \
                                \Standard @git diff@ output; both @@ -1,2 +1,2 @@ and \
                                \@@ -1 +1 @@ hunk headers are accepted. Applied in-process, no shell." :: Text)
            ]
        , "machine" .= machinePropertySchema selectable
        ]
    , "required" .= (["path", "patch"] :: [Text])
    ]

patchField :: Value -> Maybe Text
patchField v = parseMaybe (withObject "in" (.: "patch")) v
           <|> parseMaybe (withObject "in" (.: "diff")) v
