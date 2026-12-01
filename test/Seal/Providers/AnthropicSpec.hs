{-# LANGUAGE OverloadedStrings #-}
module Seal.Providers.AnthropicSpec (spec) where

import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import Test.Hspec

import Seal.Attachment (AttachmentKind (..), AttachmentRef (..), mkUploadName)
import Seal.Core.Types
import Seal.Providers.Anthropic
import Seal.Providers.Anthropic.OAuth (OAuthTokens (..))
import Seal.Providers.Class
import Seal.Security.Secrets (mkBearerToken, mkRefreshToken)


-- | An attached image and an attached file, as the transcript records them.
imageRef, fileRef :: AttachmentRef
imageRef = AttachmentRef "att_img" "cat.png"
  (either (error . T.unpack) id (mkUploadName "abc-cat.png")) KindImage "image/png" 3 "abc" Nothing
fileRef = AttachmentRef "att_file" "notes.pdf"
  (either (error . T.unpack) id (mkUploadName "abc-notes.pdf")) KindFile "application/pdf" 9 "abc" Nothing

spec :: Spec
spec = describe "Seal.Providers.Anthropic" $ do
  it "encodes an attached image as a base64 image block and a file as its note" $ do
    let msg = Message User
          [ CbAttachment imageRef (ImageData (Just "PNG"))
          , CbAttachment fileRef noImageData
          , CbText "look"
          ]
        req = CompletionRequest (ModelId "m") Nothing [msg] [] ToolAuto 16
        blocks = parseMaybe (withObject "r" (\o -> do
          msgs <- o .: "messages"
          case msgs of
            [Object m] -> m .: "content"
            _ -> fail "expected one message")) (encodeRequest req) :: Maybe [Value]
    case blocks of
      Just [img, note, txt] -> do
        img `shouldBe` object
          [ "type" .= ("image" :: String)
          , "source" .= object
              [ "type" .= ("base64" :: String)
              , "media_type" .= ("image/png" :: String)
              , "data" .= ("UE5H" :: String) ] ]
        parseMaybe (withObject "b" (.: "text")) note `shouldSatisfy`
          maybe False (T.isInfixOf "uploads/abc-notes.pdf")
        txt `shouldBe` object ["type" .= ("text" :: String), "text" .= ("look" :: String)]
      other -> expectationFailure ("content: " <> show other)

  it "names an image whose bytes are not loaded instead of dropping it" $ do
    let req = CompletionRequest (ModelId "m") Nothing
                [Message User [CbAttachment imageRef noImageData]] [] ToolAuto 16
    show (encode (encodeRequest req)) `shouldSatisfy` T.isInfixOf "no longer available" . T.pack

  it "encodeRequest emits model + max_tokens + tagged content" $ do
    let req = CompletionRequest (ModelId "claude-opus-4-8") Nothing
                [textMsg User "hi"] [] ToolAuto 1024
        v = encodeRequest req
    v `shouldBe` object
      [ "model"      .= ("claude-opus-4-8" :: String)
      , "max_tokens" .= (1024 :: Int)
      , "messages"   .= [object [ "role"    .= ("user" :: String)
                                 , "content" .= [object [ "type" .= ("text" :: String)
                                                         , "text" .= ("hi" :: String)]]]]
      ]

  it "encodeRequest includes input_schema for a real tool schema" $ do
    let realSchema = object
          [ "type" .= ("object" :: String)
          , "properties" .= object ["path" .= object ["type" .= ("string" :: String)]]
          ]
        tool = ToolDefinition (OpName "FILE_READ") "read a file" realSchema
        req  = CompletionRequest (ModelId "m") Nothing [textMsg User "hi"]
                 [tool] ToolAuto 16
    case parseMaybe (withObject "req" (.: "tools")) (encodeRequest req) :: Maybe [Value] of
      Just [t] -> t `shouldBe` object
        [ "name" .= ("FILE_READ" :: String)
        , "description" .= ("read a file" :: String)
        , "input_schema" .= realSchema
        ]
      _ -> expectationFailure "expected one tool"

  it "encodeRequest omits input_schema when the tool schema is the on-demand stub" $ do
    let tool = ToolDefinition (OpName "FILE_READ") "read a file" stubSchema
        req  = CompletionRequest (ModelId "m") Nothing [textMsg User "hi"]
                 [tool] ToolAuto 16
    case parseMaybe (withObject "req" (.: "tools")) (encodeRequest req) :: Maybe [Value] of
      Just [t] -> do
        t `shouldBe` object
          [ "name" .= ("FILE_READ" :: String)
          , "description" .= ("read a file" :: String)
          ]
        case parseMaybe (withObject "tool" (.: "input_schema")) t of
          Just (_ :: Value) -> expectationFailure "input_schema should be omitted for stubs"
          Nothing            -> pure ()
      _ -> expectationFailure "expected one tool"

  it "decodeResponse parses text + stop_reason + usage" $ do
    let body = object
          [ "content"     .= [object ["type" .= ("text" :: String), "text" .= ("yo" :: String)]]
          , "stop_reason" .= ("end_turn" :: String)
          , "usage"       .= object ["input_tokens" .= (3 :: Int), "output_tokens" .= (1 :: Int)]
          ]
    decodeResponse body `shouldBe`
      Right (CompletionResponse [CbText "yo"] StopEnd (Usage 3 1))

  it "decodeResponse parses a tool_use block" $ do
    let body = object
          [ "content"     .= [object [ "type"  .= ("tool_use" :: String)
                                      , "id"    .= ("tc-1" :: String)
                                      , "name"  .= ("FILE_READ" :: String)
                                      , "input" .= object ["path" .= ("a.txt" :: String)]]]
          , "stop_reason" .= ("tool_use" :: String)
          , "usage"       .= object ["input_tokens" .= (5 :: Int), "output_tokens" .= (2 :: Int)]
          ]
    decodeResponse body `shouldBe`
      Right (CompletionResponse
              [CbToolUse (ToolCallId "tc-1") (OpName "FILE_READ")
                         (object ["path" .= ("a.txt" :: String)])]
              StopToolUse (Usage 5 2))

  it "decodeResponse parses a thinking block" $ do
    let body = object
          [ "content"     .= [object ["type" .= ("thinking" :: String), "thinking" .= ("let me reason" :: String)]]
          , "stop_reason" .= ("end_turn" :: String)
          , "usage"       .= object ["input_tokens" .= (3 :: Int), "output_tokens" .= (1 :: Int)]
          ]
    decodeResponse body `shouldBe`
      Right (CompletionResponse [CbThinking "let me reason"] StopEnd (Usage 3 1))

  it "decodeResponse parses thinking + text blocks (preserving order)" $ do
    let body = object
          [ "content"     .= [ object ["type" .= ("thinking" :: String), "thinking" .= ("reasoning" :: String)]
                             , object ["type" .= ("text" :: String), "text" .= ("answer" :: String)]
                             ]
          , "stop_reason" .= ("end_turn" :: String)
          , "usage"       .= object ["input_tokens" .= (3 :: Int), "output_tokens" .= (1 :: Int)]
          ]
    decodeResponse body `shouldBe`
      Right (CompletionResponse
              [CbThinking "reasoning", CbText "answer"]
              StopEnd (Usage 3 1))

  it "live completion (opt-in)" $ pendingWith "needs ANTHROPIC_API_KEY"

  describe "apiKeyHeaders" $
    it "sends x-api-key and no authorization" $ do
      let hs = apiKeyHeaders "sk-123"
      lookup "x-api-key" hs `shouldBe` Just "sk-123"
      lookup "authorization" hs `shouldBe` Nothing
      lookup "anthropic-version" hs `shouldBe` Just "2023-06-01"

  describe "oauthHeaders" $
    it "sends Bearer + oauth beta and no x-api-key" $ do
      let hs = oauthHeaders "tok-abc"
      lookup "authorization" hs `shouldBe` Just "Bearer tok-abc"
      lookup "anthropic-beta" hs `shouldBe` Just "oauth-2025-04-20"
      lookup "x-api-key" hs `shouldBe` Nothing

  describe "httpErrorText" $ do
    it "429 gives a friendly rate-limit message and does not echo the raw body" $ do
      let raw = "{\"error\":{\"type\":\"rate_limit_error\",\"message\":\"Error\"}}"
          msg = httpErrorText 429 raw
      msg `shouldSatisfy` ("429" `T.isInfixOf`)
      msg `shouldSatisfy` ("rate limit" `T.isInfixOf`)
      msg `shouldSatisfy` ("retry" `T.isInfixOf`)
      -- the terse body is unhelpful, so it must NOT be dumped into the message
      T.isInfixOf "rate_limit_error" msg `shouldBe` False

    it "other statuses include the code and the full response body" $ do
      let msg = httpErrorText 400 "invalid request: bad field"
      msg `shouldSatisfy` ("400" `T.isInfixOf`)
      msg `shouldSatisfy` ("invalid request: bad field" `T.isInfixOf`)

  describe "ensureFresh" $ do
    it "refreshes, updates the ref, and persists when the token is expired" $ do
      let stale = OAuthTokens (mkBearerToken "old") (mkRefreshToken "old-r")
                              (posixSecondsToUTCTime 0)          -- 1970: expired
          fresh = OAuthTokens (mkBearerToken "new") (mkRefreshToken "new-r")
                              (posixSecondsToUTCTime 4102444800) -- 2100: valid
      ref       <- newIORef stale
      persisted <- newIORef (Nothing :: Maybe OAuthTokens)
      let sess = OAuthSession
            { osTokens  = ref
            , osRefresh = \_ -> pure (Right fresh)
            , osPersist = writeIORef persisted . Just
            }
      r <- ensureFresh sess
      case r of
        Left e   -> expectationFailure (T.unpack e)
        Right ts -> otExpiresAt ts `shouldBe` posixSecondsToUTCTime 4102444800
      readIORef ref >>= \t -> otExpiresAt t `shouldBe` posixSecondsToUTCTime 4102444800
      readIORef persisted >>= \mp ->
        (otExpiresAt <$> mp) `shouldBe` Just (posixSecondsToUTCTime 4102444800)

    it "does NOT refresh when the token is still valid" $ do
      let valid = OAuthTokens (mkBearerToken "ok") (mkRefreshToken "ok-r")
                              (posixSecondsToUTCTime 4102444800) -- 2100
      ref    <- newIORef valid
      called <- newIORef (0 :: Int)
      let sess = OAuthSession
            { osTokens  = ref
            , osRefresh = \_ -> modifyThenFail called
            , osPersist = \_ -> pure ()
            }
      r <- ensureFresh sess
      case r of
        Left e  -> expectationFailure (T.unpack e)
        Right _ -> pure ()
      readIORef called `shouldReturn` 0
  where
    -- osRefresh must never run in the "still valid" case; if it does, record it.
    modifyThenFail ref = do
      modifyIORef' ref (+ 1)
      pure (Left "should not be called")
