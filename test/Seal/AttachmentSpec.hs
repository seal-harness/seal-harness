{-# LANGUAGE OverloadedStrings #-}
-- | Tests for the pure attachment rules ('Seal.Attachment'): the stored
-- file name, the upload id, the size limits and the image check by bytes.
module Seal.AttachmentSpec (spec) where

import Data.Aeson qualified as A
import Data.Bits (shiftR, (.&.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.Text qualified as T
import Data.Word (Word8)
import Test.Hspec
import Test.QuickCheck hiding ((.&.))

import Seal.Attachment

-- | A minimal PNG header with the given width and height (signature +
-- IHDR chunk start). Enough for the format and size check.
pngHeader :: Int -> Int -> ByteString
pngHeader w h = BS.concat
  [ BS.pack [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
  , BS.pack [0, 0, 0, 13], "IHDR", be32 w, be32 h
  , BS.pack [8, 6, 0, 0, 0], BS.replicate 4 0 ]

gifHeader :: Int -> Int -> ByteString
gifHeader w h = "GIF89a" <> le16 w <> le16 h <> BS.replicate 3 0

-- | A JPEG start with an APP0 segment and then a baseline SOF0.
jpegHeader :: Int -> Int -> ByteString
jpegHeader w h = BS.concat
  [ BS.pack [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10], "JFIF\0", BS.replicate 9 0
  , BS.pack [0xFF, 0xC0, 0x00, 0x11, 0x08], be16 h, be16 w, BS.replicate 10 0 ]

webpVp8xHeader :: Int -> Int -> ByteString
webpVp8xHeader w h = BS.concat
  [ "RIFF", BS.replicate 4 0, "WEBP", "VP8X", BS.pack [10, 0, 0, 0]
  , BS.replicate 4 0, le24 (w - 1), le24 (h - 1) ]

be32 :: Int -> ByteString
be32 n = BS.pack [byte (n `shiftR` 24), byte (n `shiftR` 16), byte (n `shiftR` 8), byte n]

be16 :: Int -> ByteString
be16 n = BS.pack [byte (n `shiftR` 8), byte n]

le16 :: Int -> ByteString
le16 n = BS.pack [byte n, byte (n `shiftR` 8)]

le24 :: Int -> ByteString
le24 n = BS.pack [byte n, byte (n `shiftR` 8), byte (n `shiftR` 16)]

byte :: Int -> Word8
byte n = fromIntegral (n .&. 0xFF)

-- | File names as a browser might send them: any characters, bounded.
newtype AnyName = AnyName T.Text deriving stock (Show)
instance Arbitrary AnyName where
  arbitrary = AnyName . T.pack <$> resize 300 (listOf (oneof
    [ elements "./\\-_ \t\n\0aZ9~$'\"`;|&<>*?", arbitrary ]))

isSafeChar :: Char -> Bool
isSafeChar c = isAsciiLower c || isAsciiUpper c || isDigit c || c `elem` ("._-" :: String)

hexDigest :: T.Text
hexDigest = T.replicate 64 "a"

spec :: Spec
spec = describe "Seal.Attachment" $ do
  describe "limits" $ do
    it "allows 20 MB per file and 10 attachments per message" $ do
      maxAttachmentBytes `shouldBe` 20 * 1024 * 1024
      maxAttachmentsPerMessage `shouldBe` 10
    it "keeps the image limits within the per-file limit" $ do
      maxImageBytes `shouldSatisfy` (<= maxAttachmentBytes)
      maxImageSide `shouldBe` 8000

  describe "cleanFileName" $ do
    it "keeps an ordinary name" $
      cleanFileName "report-2026.pdf" `shouldBe` "report-2026.pdf"
    it "drops the directory part and leading dots and dashes" $ do
      cleanFileName "../../etc/passwd" `shouldBe` "passwd"
      cleanFileName "C:\\Users\\me\\.env" `shouldBe` "env"
      cleanFileName "--help" `shouldBe` "help"
    it "replaces spaces and other characters" $
      cleanFileName "my photo (1).jpg" `shouldBe` "my_photo_1_.jpg"
    it "falls back to a fixed name when nothing is left" $ do
      cleanFileName "" `shouldBe` "file"
      cleanFileName ".." `shouldBe` "file"
      cleanFileName "\0\n" `shouldBe` "file"
    it "keeps the extension when it shortens a long name" $ do
      let long = T.replicate 300 "x" <> ".tar"
      T.length (cleanFileName long) `shouldSatisfy` (<= maxFileNameLength)
      cleanFileName long `shouldSatisfy` T.isSuffixOf ".tar"
    it "only ever yields safe, bounded names that don't start with a dot or dash" $
      property $ \(AnyName n) ->
        let c = cleanFileName n
        in T.all isSafeChar c
             && not (T.null c)
             && T.length c <= maxFileNameLength
             && not (T.isPrefixOf "." c || T.isPrefixOf "-" c)

  describe "displayName" $
    it "removes control characters and bounds the length" $ do
      displayName "a\nb\0c.txt" `shouldBe` "abc.txt"
      T.length (displayName (T.replicate 400 "x")) `shouldBe` 255
      displayName "\n" `shouldBe` "file"

  describe "uploadNameFor" $ do
    it "prefixes a short hash" $
      uploadNameText (uploadNameFor hexDigest "a.txt" Nothing) `shouldBe` "aaaaaaaaaaaa-a.txt"
    it "gives an image the extension of its real format" $ do
      uploadNameText (uploadNameFor hexDigest "photo.jpg" (Just ImagePng))
        `shouldBe` "aaaaaaaaaaaa-photo.jpg.png"
      uploadNameText (uploadNameFor hexDigest "photo.PNG" (Just ImagePng))
        `shouldBe` "aaaaaaaaaaaa-photo.PNG"
    it "always yields a name the validator accepts" $
      property $ \(AnyName n) mFmt ->
        let u = uploadNameFor hexDigest n (fmap toEnumFormat mFmt)
        in mkUploadName (uploadNameText u) == Right u

  describe "mkUploadName" $ do
    it "refuses path parts, leading dots or dashes, control characters and long names" $ do
      mapM_ (\bad -> mkUploadName bad `shouldSatisfy` isLeft)
        [ "", "a/b", "..", ".env", "-rf", "a\0b", "a\nb", "a b", T.replicate 200 "a" ]
    it "maps to a path under uploads/" $
      fmap uploadRelPath (mkUploadName "abc-x.png") `shouldBe` Right "uploads/abc-x.png"
    it "reads back a stored path" $ do
      fmap uploadNameText (uploadNameFromPath "uploads/abc-x.png") `shouldBe` Right "abc-x.png"
      uploadNameFromPath "uploads/../x" `shouldSatisfy` isLeft
      uploadNameFromPath "other/abc" `shouldSatisfy` isLeft

  describe "mkUploadId" $ do
    it "accepts short ids made of letters, digits, dash and underscore" $
      fmap uploadIdText (mkUploadId "u_1-AB") `shouldBe` Right "u_1-AB"
    it "refuses empty, long or odd ids" $
      mapM_ (\bad -> mkUploadId bad `shouldSatisfy` isLeft)
        ["", T.replicate 65 "a", "a b", "a/b", "ä"]

  describe "sniffImage (bytes decide, not names)" $ do
    it "reads PNG, GIF, JPEG and WebP sizes" $ do
      sniffImage (pngHeader 640 480) `shouldBe` Just (ImagePng, 640, 480)
      sniffImage (gifHeader 10 20) `shouldBe` Just (ImageGif, 10, 20)
      sniffImage (jpegHeader 300 200) `shouldBe` Just (ImageJpeg, 300, 200)
      sniffImage (webpVp8xHeader 1024 768) `shouldBe` Just (ImageWebp, 1024, 768)
    it "does not take SVG, HTML or truncated headers for images" $ do
      sniffImage "<svg xmlns='http://www.w3.org/2000/svg'/>" `shouldBe` Nothing
      sniffImage "<html><script>x</script></html>" `shouldBe` Nothing
      sniffImage (BS.take 12 (pngHeader 1 1)) `shouldBe` Nothing
      sniffImage (BS.pack [0xFF, 0xD8, 0xFF]) `shouldBe` Nothing
    it "never crashes on arbitrary bytes" $
      property $ \ws -> sniffImage (BS.pack (take 512 ws)) `seq` True

  describe "classifyUpload" $ do
    it "treats a real image within the limits as an image" $
      classifyUpload "image/png" (pngHeader 100 100) `shouldBe` (KindImage, "image/png")
    it "ignores the declared type: image bytes are an image, other bytes a file" $ do
      classifyUpload "text/plain" (gifHeader 4 4) `shouldBe` (KindImage, "image/gif")
      classifyUpload "image/png" "hello" `shouldBe` (KindFile, "image/png")
    it "treats an image over the pixel bound as a plain file" $
      fst (classifyUpload "image/png" (pngHeader 9000 10)) `shouldBe` KindFile
    it "keeps only a well-formed declared type for a file" $ do
      snd (classifyUpload "Application/PDF; charset=x" "x") `shouldBe` "application/pdf"
      snd (classifyUpload "<script>" "x") `shouldBe` "application/octet-stream"

  describe "AttachmentRef" $ do
    it "round-trips through JSON" $ do
      let ref = AttachmentRef
            { _attachmentRef_id = "att_1"
            , _attachmentRef_name = "photo.png"
            , _attachmentRef_file = uploadNameFor hexDigest "photo.png" (Just ImagePng)
            , _attachmentRef_kind = KindImage
            , _attachmentRef_mediaType = "image/png"
            , _attachmentRef_size = 42
            , _attachmentRef_sha256 = hexDigest
            , _attachmentRef_pixels = Just (ImageSize 640 480)
            }
      A.decode (A.encode ref) `shouldBe` Just ref
      A.decode (A.encode ref { _attachmentRef_pixels = Nothing }) `shouldBe` Just ref { _attachmentRef_pixels = Nothing }
    it "reads a reference recorded before sizes were kept" $
      fmap _attachmentRef_pixels (A.decode
        "{\"attachmentId\":\"a\",\"name\":\"n\",\"path\":\"uploads/abc-n.png\",\"kind\":\"image\",\"mediaType\":\"image/png\",\"size\":1,\"sha256\":\"x\"}")
        `shouldBe` Just Nothing

  describe "imageSizeOf" $ do
    it "reads an image's size from its header" $
      imageSizeOf "" (pngHeader 640 480) `shouldBe` Just (ImageSize 640 480)
    it "has no size for a plain file or an image kept as a file" $ do
      imageSizeOf "" "hello" `shouldBe` Nothing
      imageSizeOf "" (pngHeader 9000 10) `shouldBe` Nothing
  where
    isLeft = either (const True) (const False)
    toEnumFormat :: Bool -> ImageFormat
    toEnumFormat b = if b then ImagePng else ImageJpeg
