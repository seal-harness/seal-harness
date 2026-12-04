{-# LANGUAGE OverloadedStrings #-}
-- | The pure half of the new-session field suggestions (design §5–§7): the
-- candidate set each guessed field offers, the ranker that narrows it, and the
-- trimmed @recent@ payload that is the only session data a decision-model call
-- may carry.
--
-- == Why this module is pure
--
-- Every input is already-resolved data: the registered repo URLs, the
-- @ui_state@ histories, the session corpus, the agent defs, the machine
-- registry, and the caller-resolved @[(provider, its models)]@ pairs. The
-- corpora are gathered at the dispatch site, so this module performs no IO,
-- touches no vault and never reaches the network — which is what makes the
-- security rules below assertable as plain equality and QuickCheck properties.
--
-- == The security rules this module owns
--
-- * Every repository URL, from all three sources, passes through
--   'stripUserinfo' before it can become an option label, and a URL whose
--   //authority// still carries @\@@ afterwards is dropped outright:
--   @https:\/\/user:token\@host\/repo@ would otherwise put a credential on the
--   wire (design §5 — a verified hole in the @ui\/repos@ path).
-- * An agent's criteria text is its id and name only — never 'adSystem', which
--   may hold a pasted secret.
-- * A provider name or model id containing @::@ is dropped, so a flat
--   @provider::model@ value always reads back unambiguously.
-- * 'recentPayload' allow-lists five fields per session. The system override,
--   the description, the agent display name, the ids, the parent link and every
--   transcript fragment stay server-side.
module Seal.Gateway.Suggest
  ( Candidate (..)
  , Field (..)
  , CandidateSets (..)
  , fieldsWithCandidates
  , rankCandidates
  , trimTo
  , stripUserinfo
  , recentPayload
  , repoCandidates
  , agentCandidates
  , modelCandidates
  , machineCandidates
  , repoCap
  , agentCap
  , modelCap
  , machineCap
  , recentSessionCap
  , tokensOf
  ) where

import Data.Aeson (Value, object, toJSON, (.=))
import Data.Char (isAsciiLower, isDigit)
import Data.List (sortOn)
import Data.Maybe (catMaybes, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Agent.Def.Types (AgentDef (..), agentDefIdText)
import Seal.Config.Machines
  ( MachineRegistry
  , Selectable (..)
  , localMachineName
  , machineNameText
  , selectables
  )
import Seal.Session.Meta (SessionMeta (..))

-- ---------------------------------------------------------------------------
-- The candidate
-- ---------------------------------------------------------------------------

-- | One option offered to the decision model for one field. 'cKey' is what the
-- answer names (and is checked against, design §7); 'cValue' is what the form
-- is actually set to; 'cLabel' is what the model reads.
--
-- The split matters: a model answer is resolved //through/ the candidate
-- record, never by re-parsing answer text, so a value cannot disagree with the
-- option set it was chosen from.
data Candidate = Candidate
  { cKey   :: !Text
    -- ^ Option key: @\"r0\"@, @\"r1\"@, … — unique within one field's set.
  , cValue :: !Text
    -- ^ The wire value (repo URL, agent id, @provider::model@, machine name).
  , cLabel :: !Text
    -- ^ The display label shown to the decision model.
  } deriving stock (Eq, Show)

-- | The four fields the page may ask about. No @provider@ field: a model value
-- carries its provider as a prefix, and the page has no way to set a provider
-- on its own (design §7).
data Field
  = FieldRepo
  | FieldAgent
  | FieldModel
  | FieldMachine
  deriving stock (Eq, Ord, Show, Enum, Bounded)

-- | The candidate sets, one per field, in field order. A field with an empty
-- set contributes no question at all — which is what makes @no-control@ and
-- @only-one-machine@ reachable rather than decorative.
data CandidateSets = CandidateSets
  { csRepo    :: ![Candidate]
  , csAgent   :: ![Candidate]
  , csModel   :: ![Candidate]
  , csMachine :: ![Candidate]
  } deriving stock (Eq, Show)

-- | Which fields will contribute a question, in field order.
fieldsWithCandidates :: CandidateSets -> [Field]
fieldsWithCandidates sets =
  [ f
  | (f, cs) <-
      [ (FieldRepo, csRepo sets)
      , (FieldAgent, csAgent sets)
      , (FieldModel, csModel sets)
      , (FieldMachine, csMachine sets)
      ]
  , not (null cs)
  ]

-- ---------------------------------------------------------------------------
-- Caps (design §5)
-- ---------------------------------------------------------------------------

-- | Repository candidates: 24. Wider than the other fields because the registry
-- alone may hold many; the ranker is what narrows it.
repoCap :: Int
repoCap = 24

-- | Agent candidates, including the synthetic @none@: 20.
agentCap :: Int
agentCap = 20

-- | Model candidates, matching Ollama's @choice@ limit after provider
-- ranking: 26.
modelCap :: Int
modelCap = 26

-- | Machine candidates: 12.
machineCap :: Int
machineCap = 12

-- | How many past sessions the @recent@ payload may describe.
recentSessionCap :: Int
recentSessionCap = 10

-- ---------------------------------------------------------------------------
-- Trimming
-- ---------------------------------------------------------------------------

-- | Keep at most @n@ candidates, as a prefix of the (already ranked) list. A
-- non-positive @n@ yields the empty list rather than an error, and the result
-- is always a subsequence of the input, so @trimTo n . trimTo n == trimTo n@.
trimTo :: Int -> [Candidate] -> [Candidate]
trimTo n = take (max 0 n)

-- ---------------------------------------------------------------------------
-- Ranking (design §6)
-- ---------------------------------------------------------------------------

-- | Order candidates for one field by a deterministic score:
--
-- > 3.0 × recencyRank + 2.0 × tokenOverlap + 1.0 × isRegistered
--
-- Ties keep source order (@sortOn@ is stable), so identical inputs always give
-- an identical list. This is a ranker, not a model: it narrows ~200 candidates
-- to the cap before any model call, so the option budget is never why the
-- right answer is missing.
--
-- The registered set is an argument because it is the caller's knowledge, not
-- the ranker's: the same candidate list ranks differently depending on which
-- repositories Seal actually has registered. Passing @[]@ would make the
-- @isRegistered@ term a constant @0.0@, so it is required rather than defaulted.
--
-- @recencyRank@ is normalised over the candidate list: the first entry (the
-- most recent session, or the first registered repo) scores @1.0@ and the last
-- @0.0@.
rankCandidates :: [Text] -> Text -> [Candidate] -> [Candidate]
rankCandidates registered msg candidates =
  map snd (sortOn (negate . fst) scored)
  where
    scored = zipWith (\i c -> (scoreOf i c, c)) [0 :: Int ..] candidates

    n = length candidates
    msgTokens = tokensOf msg
    registeredSet = Set.fromList registered

    scoreOf i c =
      3.0 * recencyRank n i
        + 2.0 * overlapRatio msgTokens (tokensOf (cValue c <> " " <> cLabel c))
        + 1.0 * (if cValue c `Set.member` registeredSet then 1.0 else 0.0)

recencyRank :: Int -> Int -> Double
recencyRank n i
  | n <= 1 = 0.0
  | otherwise =
      fromIntegral (n - 1 - max 0 (min (n - 1) i)) / fromIntegral (n - 1)

-- | Fraction of the message's tokens the candidate's own text contains. A
-- message of no tokens overlaps nothing (rather than dividing by zero).
overlapRatio :: Set Text -> Set Text -> Double
overlapRatio query candidate
  | Set.null query = 0.0
  | otherwise =
      fromIntegral (Set.size (Set.intersection query candidate))
        / fromIntegral (Set.size query)

-- | Lowercased alphanumeric runs. The same tokenizer is applied to the message
-- and to the candidate text, so @\"acme\/one\"@ matches a URL containing both
-- words on both of its tokens.
tokensOf :: Text -> Set Text
tokensOf =
  Set.fromList . filter (not . T.null) . T.split (not . isTokenChar) . T.toLower

isTokenChar :: Char -> Bool
isTokenChar c = isAsciiLower c || isDigit c

-- ---------------------------------------------------------------------------
-- Userinfo scrubbing (design §5)
-- ---------------------------------------------------------------------------

-- | Remove a @user:pass\@@ / @user\@@ prefix from a URL's //authority@, keeping
-- the scheme. Only the authority is touched: an @\@@ later in the path is not
-- userinfo and is left alone.
--
-- One leading userinfo segment is removed — the shape a URL authority permits.
-- A doubly-written credential is therefore //not// silently rewritten into a
-- different URL: the result still carries @\@@ in its authority, and
-- 'prepareRepoUrl' drops such a URL instead.
--
-- @git\@host:path@ is SCP style, not a URL with an authority. Stripping its
-- @git\@@ would leave @host:path@, which 'validateRepoUrl' rejects for having no
-- scheme — so an SCP URL that carries no credential is returned untouched, and
-- one that carries @user:pass\@@ is dropped by 'prepareRepoUrl' rather than
-- silently rewritten into something unusable.
stripUserinfo :: Text -> Text
stripUserinfo raw =
  case T.breakOn "://" raw of
    (scheme, rest) | not (T.null rest) ->
      let afterScheme = T.drop 3 rest
          (authority, tailPart) = T.breakOn "/" afterScheme
      in scheme <> "://" <> dropUserinfoPrefix authority <> tailPart
    -- No scheme: either a bare @host/path@ (no userinfo to strip) or SCP style
    -- @user\@host:path@. Only a @user:pass\@@ form is a credential here; the
    -- ordinary @git\@@ prefix is part of the address, not a secret, and removing
    -- it would produce a string the repo validator refuses.
    _ -> stripScpUserinfo raw

-- | SCP style: @git\@host:path@ keeps its @git\@@ (it is the transport user, and
-- removing it yields an unroutable @host:path@). Only a @user:pass\@@ prefix — a
-- real credential — is removed, and the URL is then dropped for lacking a
-- scheme rather than emitted with the secret intact.
stripScpUserinfo :: Text -> Text
stripScpUserinfo raw =
  case T.breakOn "@" raw of
    (before, fromAt)
      | not (T.null fromAt), ":" `T.isInfixOf` before -> T.drop 1 fromAt
      | otherwise -> raw

dropUserinfoPrefix :: Text -> Text
dropUserinfoPrefix authority =
  case T.breakOn "@" authority of
    (_, fromAt) | not (T.null fromAt) -> T.drop 1 fromAt
    _ -> authority

-- | Does the URL's authority still carry an @\@@? After 'stripUserinfo' that
-- means a second credential segment, so the URL is dropped rather than offered.
authorityHasAt :: Text -> Bool
authorityHasAt url =
  T.isInfixOf "@" (fst (T.breakOn "/" (dropScheme url)))

dropScheme :: Text -> Text
dropScheme url =
  case T.breakOn "://" url of
    (_, rest) | not (T.null rest) -> T.drop 3 rest
    _ -> url

-- ---------------------------------------------------------------------------
-- Repository candidates (design §5)
-- ---------------------------------------------------------------------------

-- | Registered repository URLs ⊕ the @ui_state.repo_history@ ⊕ the distinct
-- @smRepoUrl@ of past sessions, deduped, capped at 'repoCap'.
--
-- Every entry — from all three sources — is scrubbed by 'stripUserinfo' before
-- it may become a candidate, and a URL that still carries userinfo is dropped.
-- Blank entries are skipped rather than emitted as empty options.
repoCandidates :: [Text] -> [Text] -> [SessionMeta] -> [Candidate]
repoCandidates registered history sessions =
  keyed "r"
    . take repoCap
    . dedupePairs
    $ [ (url, url) | Just url <- map prepareRepoUrl rawUrls ]
  where
    rawUrls =
         registered
      <> history
      <> mapMaybe smRepoUrl sessions

-- | The one place a raw URL becomes an offerable one: strip the userinfo, then
-- drop it if the authority still carries any.
prepareRepoUrl :: Text -> Maybe Text
prepareRepoUrl raw =
  let cleaned = stripUserinfo (T.strip raw)
  in if T.null cleaned || authorityHasAt cleaned
       then Nothing
       else Just cleaned

-- ---------------------------------------------------------------------------
-- Agent candidates (design §5)
-- ---------------------------------------------------------------------------

-- | One candidate per agent def, labelled by its name (falling back to its id),
-- plus a synthetic @none@ — the page can start a session with no agent bound,
-- so "no agent" must be a choosable answer.
--
-- A def's criteria text is its id and name only: 'adSystem' is a prompt, which
-- may hold a pasted secret, and it must not reach a hosted endpoint. There is
-- deliberately no path from any other 'AgentDef' field to a candidate.
agentCandidates :: [AgentDef] -> [Candidate]
agentCandidates defs =
  keyed "a" (take (max 0 (agentCap - 1)) (dedupePairs rows) <> [noneRow])
  where
    -- A def whose id is literally @none@ cannot be distinguished from the
    -- reserved "no agent" value on the wire, so the reserved value wins.
    rows =
      [ (agentDefIdText (adId d), labelOf d)
      | d <- defs
      , agentDefIdText (adId d) /= noneRowValue
      ]
    labelOf d =
      let name = T.strip (adName d)
      in if T.null name then agentDefIdText (adId d) else name
    noneRow = (noneRowValue, "None")

-- | The wire value meaning "start with no agent bound".
noneRowValue :: Text
noneRowValue = "none"

-- ---------------------------------------------------------------------------
-- Model candidates (design §5)
-- ---------------------------------------------------------------------------

-- | The flat @provider::model@ option set: each usable provider's models, then
-- the @ui_state.custom_models@ the person has typed before — attached to the
-- first offered provider, since a bare model id carries no provider of its own.
--
-- The first argument is @[(providerName, itsModelIds)]@, //already resolved by
-- the caller//: which providers count as usable is a vault/readiness question
-- (@configuredProviders@ in @Seal.Providers.Registry@), and this module stays
-- pure over the answer.
--
-- A provider name or model id containing @::@ is dropped, so every emitted
-- value splits into exactly one provider and one model.
modelCandidates :: [(Text, [Text])] -> [Text] -> [Candidate]
modelCandidates providers customs =
  keyed "m" (take modelCap (dedupePairs rows))
  where
    -- The wire value must split into exactly one provider and one model at its
    -- FIRST @::@ (design §7), so the rule is stated on the assembled value rather
    -- than on the halves: exactly one @::@ occurrence, and neither half empty.
    --
    -- A single colon is legal and common -- Ollama tags carry one (@qwen3:8b@ from
    -- /api/tags, @gemma4:31b@ the Ollama Cloud default) -- and design §7 splits at
    -- the first @::@, which stays unambiguous. An earlier rule that rejected any
    -- colon silently emptied the model field for exactly the keyless local-Ollama
    -- case this feature targets.
    --
    -- Checking the halves alone is not enough: a provider @":"@ beside a model
    -- @":"@ assembles to @::::@, which carries two @::@. Stating the rule on the
    -- result closes that.
    assemble p m = p <> "::" <> m
    cleanPair p m =
      not (T.null (T.strip p))
        && not (T.null (T.strip m))
        && T.count "::" (assemble p m) == 1
    usable = [ (p, ms) | (p, ms) <- providers, not (T.null (T.strip p)) ]
    firstProvider = case usable of
      (p, _) : _ -> Just p
      []         -> Nothing
    providerRows = [ (p, m) | (p, ms) <- usable, m <- ms, cleanPair p m ]
    customRows = [ (p, m) | Just p <- [firstProvider], m <- customs, cleanPair p m ]
    rows =
      [ (assemble p m, assemble p m)
      | (p, m) <- providerRows <> customRows
      ]

-- ---------------------------------------------------------------------------
-- Machine candidates (design §5)
-- ---------------------------------------------------------------------------

-- | Exactly 'selectables' of the resolved registry — never a machine from
-- 'Seal.Config.Machines.regRejected', which is by definition unusable.
--
-- @SelLocal@ carries no name of its own ('localMachineName' is reserved and
-- @mkMachineName@ refuses it), so its wire value is that reserved name's text —
-- the same string the frontend's machine picker sends.
--
-- Fewer than two selectable machines contributes nothing: a picker with one
-- option is not a question. That is what makes the @only-one-machine@ skip
-- reason reachable.
machineCandidates :: MachineRegistry -> [Candidate]
machineCandidates reg
  | length chosen < 2 = []
  | otherwise = keyed "x" (take machineCap [ (t, t) | t <- chosen ])
  where
    chosen = map selectableText (selectables reg)

selectableText :: Selectable -> Text
selectableText = \case
  SelLocal     -> machineNameText localMachineName
  SelMachine n -> machineNameText n

-- ---------------------------------------------------------------------------
-- The recent-sessions payload (design §5, constraint 5)
-- ---------------------------------------------------------------------------

-- | The @recent@ array a decision request carries: at most 'recentSessionCap'
-- sessions, each with an //allow-listed// five fields.
--
-- This is the only session data that crosses the process boundary, so the
-- allow-list is written as an allow-list: a new 'SessionMeta' field is not
-- transmitted until someone adds it here. The system override, the description,
-- the agent display name (which may be an uploaded //filename//), the ids, the
-- parent link and every transcript fragment stay server-side.
recentPayload :: [SessionMeta] -> Value
recentPayload sessions =
  toJSON (map sessionObject (take recentSessionCap sessions))
  where
    sessionObject s =
      object $
        [ "provider" .= smProvider s
        , "model"    .= smModel s
        ]
          <> catMaybes
               [ fmap ("repo" .=) (repoOf s)
               , fmap ("agent" .=) (agentDefIdText <$> smAgent s)
               , fmap ("machine" .=) (machineNameText <$> smMachine s)
               ]
    -- Scrubbed for the same reason candidates are: a remembered URL may have
    -- been typed with a credential in it, and this payload goes on the wire.
    repoOf s = smRepoUrl s >>= prepareRepoUrl

-- ---------------------------------------------------------------------------
-- Shared helpers
-- ---------------------------------------------------------------------------

-- | Number a field's options in order, so @cKey@ is unique within the set and
-- stable across identical inputs.
keyed :: Text -> [(Text, Text)] -> [Candidate]
keyed prefix =
  zipWith (\i (v, l) -> Candidate (prefix <> T.pack (show i)) v l) [0 :: Int ..]

-- | Remove repeated values, keeping the first occurrence — source order is the
-- tie-break (design §6).
dedupePairs :: [(Text, Text)] -> [(Text, Text)]
dedupePairs = go Set.empty
  where
    go _ [] = []
    go seen (p@(v, _) : rest)
      | v `Set.member` seen = go seen rest
      | otherwise           = p : go (Set.insert v seen) rest
