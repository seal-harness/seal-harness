{-# LANGUAGE OverloadedStrings #-}
-- | Reading the branches out of a git upload-pack advertisement: the
-- pkt-line framing, the HEAD symref, the caps, and that only names Seal
-- would take as a branch ever come out.
module Seal.SourceControl.RefAdvertSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.List (isPrefixOf, nub)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck
import Text.Printf (printf)

import Seal.SourceControl.RefAdvert
import Seal.Tools.Args (branchNameText, mkBranchName)

-- ---------------------------------------------------------------------------
-- Building advertisements
-- ---------------------------------------------------------------------------

pkt :: ByteString -> ByteString
pkt b = BC.pack (printf "%04x" (BS.length b + 4)) <> b

flush :: ByteString
flush = "0000"

sha :: ByteString
sha = BC.replicate 40 'a'

-- | An advertisement as GitHub sends it: the service line, a flush, the
-- first ref with the capabilities, the other refs, a flush.
advert :: [ByteString] -> Maybe ByteString -> [ByteString] -> ByteString
advert caps headTo refs =
  pkt "# service=git-upload-pack\n" <> flush <> body <> flush
  where
    capText = BS.intercalate " " (caps <> maybe [] (\h -> ["symref=HEAD:" <> h]) headTo)
    body = case refs of
      [] -> pkt (BC.replicate 40 '0' <> " capabilities^{}\0" <> capText <> "\n")
      _ -> pkt (sha <> " HEAD\0" <> capText <> "\n") <> mconcat [ pkt (sha <> " " <> r <> "\n") | r <- refs ]

heads :: [Text] -> [ByteString]
heads = map (("refs/heads/" <>) . TE.encodeUtf8)

names :: RefAdvert -> [Text]
names = map branchNameText . _refAdvert_branches

defaultOf :: RefAdvert -> Maybe Text
defaultOf = fmap branchNameText . _refAdvert_default

-- ---------------------------------------------------------------------------
-- Generators (bounded)
-- ---------------------------------------------------------------------------

-- | A branch name git and Seal both take.
genBranch :: Gen Text
genBranch = do
  parts <- chooseInt (1, 3)
  segs <- vectorOf parts $ do
    first <- elements (['a' .. 'z'] <> ['0' .. '9'])
    rest <- resize 12 (listOf (elements (['a' .. 'z'] <> ['A' .. 'Z'] <> ['0' .. '9'] <> "-_")))
    pure (first : rest)
  pure (T.intercalate "/" (map T.pack segs))

genBranches :: Gen [Text]
genBranches = nub <$> resize 30 (listOf genBranch)

-- | Ref names a hostile answer might carry.
genHostileRef :: Gen ByteString
genHostileRef = oneof
  [ ("refs/heads/" <>) . BS.pack <$> resize 40 (listOf arbitrary)
  , elements
      [ "refs/heads/-rf", "refs/heads/a..b", "refs/heads/HEAD", "refs/heads/x.lock", "refs/heads/sp ace"
      , "refs/heads/", "refs/heads//x", "refs/heads/x/", "refs/heads/a\tb", "refs/heads/a~1", "refs/heads/@{u}"
      , "refs/tags/v1", "refs/pull/1/head", "refs/heads/ok" ]
  ]

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = describe "Seal.SourceControl.RefAdvert" $ do
  describe "parseAdvertisement" $ do
    it "lists the branches and takes the default from the HEAD symref" $ do
      let a = advert ["multi_ack", "side-band-64k"] (Just "refs/heads/main")
                ["refs/heads/dev", "refs/heads/main", "refs/pull/1/head", "refs/tags/v1", "refs/tags/v1^{}"]
      fmap names (parseAdvertisement maxBranches a) `shouldBe` Just ["dev", "main"]
      (parseAdvertisement maxBranches a >>= defaultOf) `shouldBe` Just "main"
      fmap _refAdvert_truncated (parseAdvertisement maxBranches a) `shouldBe` Just False

    it "reads an empty repository as no branches" $ do
      let r = parseAdvertisement maxBranches (advert ["agent=git/2"] Nothing [])
      fmap names r `shouldBe` Just []
      (r >>= defaultOf) `shouldBe` Nothing

    it "has no default when HEAD names no branch" $ do
      let r = parseAdvertisement maxBranches (advert [] (Just "refs/tags/v1") ["refs/heads/main"])
      (r >>= defaultOf) `shouldBe` Nothing
      fmap names r `shouldBe` Just ["main"]

    it "takes 64-character object ids too" $ do
      let a = pkt "# service=git-upload-pack\n" <> flush
            <> pkt (BC.replicate 64 'b' <> " refs/heads/main\0symref=HEAD:refs/heads/main\n") <> flush
      fmap names (parseAdvertisement maxBranches a) `shouldBe` Just ["main"]

    it "is not an advertisement without the service line" $ do
      parseAdvertisement maxBranches "<html>sign in</html>" `shouldBe` Nothing
      parseAdvertisement maxBranches "" `shouldBe` Nothing
      parseAdvertisement maxBranches (pkt (sha <> " refs/heads/main\n") <> flush) `shouldBe` Nothing

    it "stops at the cap and says the list is cut short" $ do
      let many = [ T.pack ("b" <> show i) | i <- [1 .. 20 :: Int] ]
          r = parseAdvertisement 5 (advert [] Nothing (heads many))
      fmap names r `shouldBe` Just (take 5 many)
      fmap _refAdvert_truncated r `shouldBe` Just True

    it "says an answer cut off before its end is cut short" $ do
      let a = advert [] (Just "refs/heads/main") (heads ["main", "next"])
          r = parseAdvertisement maxBranches (BS.take (BS.length a - 6) a)
      fmap names r `shouldBe` Just ["main"]
      fmap _refAdvert_truncated r `shouldBe` Just True

    it "skips a name Seal would refuse as a branch" $ do
      let a = advert [] (Just "refs/heads/-x")
                ["refs/heads/-x", "refs/heads/a..b", "refs/heads/HEAD", "refs/heads/ok", "refs/heads/x.lock"]
      fmap names (parseAdvertisement maxBranches a) `shouldBe` Just ["ok"]
      (parseAdvertisement maxBranches a >>= defaultOf) `shouldBe` Nothing

  describe "parseAdvertisement (properties)" $ do
    prop "gives back exactly the branches advertised, in order, with the default" $
      forAll genBranches $ \bs -> forAll (if null bs then pure Nothing else Just <$> elements bs) $ \d ->
        let a = advert ["ofs-delta"] (fmap (("refs/heads/" <>) . TE.encodeUtf8) d)
                  (heads bs <> ["refs/pull/7/head", "refs/tags/v2"])
            r = parseAdvertisement maxBranches a
        in (fmap names r, r >>= defaultOf, fmap _refAdvert_truncated r) === (Just bs, d, Just False)

    prop "never gives more than the cap" $
      forAll genBranches $ \bs -> forAll (chooseInt (0, 10)) $ \cap ->
        let r = parseAdvertisement cap (advert [] Nothing (heads bs))
        in fmap (length . names) r === Just (min cap (length bs))
             .&&. fmap _refAdvert_truncated r === Just (length bs > cap)

    prop "every branch it gives is one Seal takes, whatever the answer holds" $
      forAll (resize 20 (listOf genHostileRef)) $ \refs -> forAll (elements (Nothing : map Just refs)) $ \d ->
        case parseAdvertisement maxBranches (advert [] d refs) of
          Nothing -> property False
          Just r -> conjoin
            [ counterexample (show b) (fmap branchNameText (mkBranchName b) === Right b)
            | b <- names r <> maybe [] pure (defaultOf r) ]

    prop "an answer cut anywhere gives a prefix of the branches" $
      forAll genBranches $ \bs ->
        let a = advert [] Nothing (heads bs)
        in forAll (chooseInt (0, BS.length a)) $ \n ->
             case parseAdvertisement maxBranches (BS.take n a) of
               Nothing -> property True
               Just r -> property (names r `isPrefixOf` bs)
                 .&&. (n == BS.length a || _refAdvert_truncated r)

    prop "is total over arbitrary bytes" $
      forAll (BS.pack <$> resize 400 (listOf arbitrary)) $ \junk ->
        let r = parseAdvertisement maxBranches (pkt "# service=git-upload-pack\n" <> flush <> junk)
        in isJust r .&&. maybe True (\x -> length (names x) <= maxBranches) r
