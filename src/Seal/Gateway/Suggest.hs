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
    -- * The route's request handling
  , AppliedAskDecision
  , AskDecision
  , DecisionSetup (..)
  , SkipReason (..)
  , Why (..)
  , SuggestInputs (..)
  , defaultSuggestInputs
  , handleSuggest
  , maxMessageChars
  , defaultThreshold
  ) where

import Data.Aeson (Value (..), object, toJSON, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Char (isAsciiLower, isDigit)
import Data.Foldable (toList)
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, listToMaybe, mapMaybe, maybeToList)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Agent.Def.Types (AgentDef (..), agentDefIdText, mkAgentDefId)
import Seal.Config.Machines
  ( MachineRegistry
  , Selectable (..)
  , emptyRegistry
  , localMachineName
  , machineNameText
  , selectables
  )
import Seal.ISA.Ops.Repo (validateRepoUrl)
import Seal.Providers.Decision
  ( Answer (..), DecisionError (..), DecisionRuntime, OptionKey, Question (..)
  , QuestionKey, mkOptionKey, mkQuestionKey )
import Seal.Security.Secrets (ApiKey)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Web.UiState (UiState (..))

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

-- ---------------------------------------------------------------------------
-- The route's request handling (design §4, §7)
-- ---------------------------------------------------------------------------

-- | The longest message the route will consider. A message over this many
-- characters is not something a decision model can be asked about usefully, and
-- answering costs a model call — so the route refuses before asking anything.
-- Exactly this many characters is accepted (the cap is inclusive: @>@, not @>=@).
maxMessageChars :: Int
maxMessageChars = 8000

-- | The probability a suggestion must reach to be shown, when the caller has not
-- resolved a @[decision]@ threshold. Mirrors
-- 'Seal.Config.File.defaultDecisionThreshold', repeated here so this module needs
-- no config import.
defaultThreshold :: Double
defaultThreshold = 0.6

-- | Why one field got no proposal. A closed set of Seal's own words, never
-- endpoint text (constraint 4).
data SkipReason
  = BelowThreshold
    -- ^ The endpoint answered, but with less than the configured probability.
  | OnlyOneMachine
    -- ^ Fewer than two selectable machines: a picker with one option is not a
    -- question.
  | NoControl
    -- ^ The field is open but the page cannot accept a guess for it — the page
    -- said so by naming the agent file in @known.agent@.
  | InvalidCandidate
    -- ^ The chosen candidate no longer passes the belt-and-braces checks (§7) —
    -- e.g. a @repo_history@ entry that has rotted into an invalid URL.
  deriving stock (Eq, Show)

skipReasonText :: SkipReason -> Text
skipReasonText = \case
  BelowThreshold   -> "below-threshold"
  OnlyOneMachine   -> "only-one-machine"
  NoControl        -> "no-control"
  InvalidCandidate -> "invalid-candidate"

-- | Why the whole request proposed nothing. Also closed, also Seal's own words.
-- 'Why' is only ever emitted for a request that asked nothing, never for one
-- whose single answer fell below the threshold — that case is per-field.
data Why
  = NotConfigured
    -- ^ No @[decision]@ table, @enabled = false@, no @base_url@, or a named key
    -- with a locked vault: the feature is off, so it asks nothing.
  | MessageTooLong
  | NoOpenFields
  | Unreadable
    -- ^ The endpoint's reply was not the strict shape: an unknown key, a
    -- missing @choice@, an out-of-range probability.
  | NoUsableProvider
    -- ^ The model field is open and not one provider passed
    -- @configuredProviders@ (plus readiness), so nothing could be offered.
  | BadOpen
    -- ^ @open@ named something that is not a guessable field.
  | ModelUnreachable
    -- ^ Transport failure, timeout, or a redirect we refused to follow.
  | ModelRefused
    -- ^ The endpoint answered a non-2xx status.
  deriving stock (Eq, Show)

whyText :: Why -> Text
whyText = \case
  NotConfigured     -> "not-configured"
  MessageTooLong    -> "message-too-long"
  NoOpenFields      -> "no-open-fields"
  Unreadable        -> "unreadable"
  NoUsableProvider  -> "no-usable-provider"
  BadOpen           -> "bad-open"
  ModelUnreachable  -> "model-unreachable"
  ModelRefused      -> "model-refused"

-- | The field's wire name — also its question key, which the charset rule
-- allows (@[a-z0-9_-]{1,16}@).
fieldName :: Field -> Text
fieldName = \case
  FieldRepo    -> "repo"
  FieldAgent   -> "agent"
  FieldModel   -> "model"
  FieldMachine -> "machine"

-- | The resolved decision-model configuration the route acts on. @Nothing@ in
-- 'SuggestInputs' means the feature is off, for any of the reasons 'Why' names —
-- resolving it needs config and vault access, which belongs at the dispatch
-- site, so this module only sees the answer.
data DecisionSetup = DecisionSetup
  { dsThreshold :: !Double
    -- ^ The inclusive probability gate.
  , dsApiKey    :: Maybe ApiKey
    -- ^ The @[decision] key_name@ entry, read once for this request. Held in
    -- this per-request record and passed as an /argument/ to the asker, never
    -- stored in a record that outlives the call. 'Nothing' for a keyless local
    -- endpoint, which then sends no @Authorization@ at all.
  }
-- No @Eq@ and no @Show@: this record holds an 'ApiKey'. Every other type in
-- this repo that carries one is opaque for the same reason -- a derived 'Show'
-- would put a secret into a log line the first time someone traced it.

-- | The asker seam. In production this is 'Seal.Providers.Decision.askDecision'
-- closed over a 'Seal.Providers.Decision.DecisionClient'; in tests it is a fake,
-- so nothing here touches a socket.
type AskDecision =
  DecisionRuntime -> Maybe ApiKey -> Value -> [Question]
    -> IO (Either DecisionError (Map QuestionKey Answer))

-- | The asker after the wiring has closed over its 'DecisionRuntime': what
-- 'SuggestInputs' carries, so the handler never needs to know the runtime.
type AppliedAskDecision =
  Maybe ApiKey -> Value -> [Question]
    -> IO (Either DecisionError (Map QuestionKey Answer))

-- | Everything the handler needs, gathered by the dispatch site. Every corpus
-- read already happened, and every failure of one has left its own half empty —
-- a narrow corpus never blocks a proposal (§4, the failure table).
data SuggestInputs = SuggestInputs
  { siRegisteredRepos :: [Text]
    -- ^ @rrhList (adRepoRegistry deps)@ — @[]@ when the registry could not be
    -- read. One of the three repository sources.
  , siSessions        :: [SessionMeta]
    -- ^ @listSessions@, most recent first.
  , siUiState         :: UiState
    -- ^ @getUiState@: @repo_history@, @custom_models@.
  , siAgentDefs       :: [AgentDef]
    -- ^ @adbList (adAgentDefs deps)@.
  , siMachines        :: MachineRegistry
    -- ^ The resolved registry. 'Seal.Config.Machines.emptyRegistry' when it could
    -- not be resolved — which then reads as "fewer than two machines", the
    -- @only-one-machine@ skip, never as an error.
  , siProviders       :: [(Text, [Text])]
    -- ^ The providers that are usable right now, each with the model ids to
    -- offer. Resolved by the dispatch site through
    -- @'Seal.Providers.Registry.configuredProviders'@ plus a readiness filter
    -- that drops @not-installed@ Ollama — so a merely-not-running daemon is
    -- still offered, one command away from working.
  , siDecision        :: Maybe DecisionSetup
  , siAskDecision     :: AppliedAskDecision
  }

-- | A fail-closed 'SuggestInputs': no corpus, no configuration, and an asker
-- that answers 'DecisionNotConfigured'. A request arriving before the real
-- inputs are wired therefore proposes nothing and says why, rather than
-- reaching a network.
defaultSuggestInputs :: SuggestInputs
defaultSuggestInputs = SuggestInputs
  { siRegisteredRepos = []
  , siSessions = []
  , siUiState = UiState
      { usLastOptions = Nothing, usCustomModels = [], usRepoHistory = [] }
  , siAgentDefs = []
  , siMachines = emptyRegistry
  , siProviders = []
  , siDecision = Nothing
  , siAskDecision = \_ _ _ -> pure (Left DecisionNotConfigured)
  }

-- | Answer one @POST \/api\/sessions\/suggest@ body. Always produces a JSON
-- object; the caller answers @200@ with it, whatever it says, because a failure
-- is never an error status and never changes the form (constraint 1).
--
-- The checks run in the order the design fixes, and each of the first four
-- makes **no** model call at all:
--
--   1. @message@ over 'maxMessageChars' → 'MessageTooLong'.
--   2. an unrecognised name in @open@ → 'BadOpen'.
--   3. @open@ empty → 'NoOpenFields'.
--   4. no resolved @[decision]@ → 'NotConfigured'.
--   5. the model field open with no usable provider → 'NoUsableProvider'.
--
-- Only then are candidates built and one 'AskDecision' made. Each answer is
-- gated on its own option probability (inclusive) and re-validated; the wire
-- value is taken from the candidate record, never from the answer's text.
handleSuggest :: SuggestInputs -> Value -> IO Value
handleSuggest inputs body
  | T.length message > maxMessageChars = pure (nothingToSuggest MessageTooLong)
  | otherwise = case traverse openFieldOf rawOpen of
      -- An unrecognised name is a protocol error, not a silently ignored field:
      -- a client that misspells a field would otherwise never learn why it got
      -- no guess for it.
      Nothing -> pure (nothingToSuggest BadOpen)
      Just [] -> pure (nothingToSuggest NoOpenFields)
      Just openFields0 ->
        let sets = candidateSets message mKnownRepo inputs
            -- A repository OWNS its agent. If this request will propose a
            -- repository, the agent answer is already determined: leave the field
            -- alone so the page shows "the repository's, else none", which is what
            -- a person starting that session would actually get. Asking the model
            -- would put a different (and wrong) agent beside a correct repository.
            --
            -- The page applies the same rule, but it cannot enforce it here: the
            -- ask fires before the repository guess is merged, so the page still
            -- reports agent as open. The decision has to be made where both facts
            -- are known, which is here.
            repoInPlay = FieldRepo `elem` openFields0 && not (null (csRepo sets))
            openFields
              | repoInPlay = filter (/= FieldAgent) openFields0
              | otherwise  = openFields0
            -- A field with exactly ONE candidate is not a question, but it is
            -- still an answer: there is nothing to choose between, so filling it
            -- is deterministic and needs no model at all. Dropping it (as an
            -- earlier revision did) is why a single registered repository never
            -- got a repo guess, which is the ordinary small install.
            forced0 =
              [ (f, cs) | f <- openFields, let cs = candidatesOf sets f, length cs == 1 ]
            forced = [ (f, c) | (f, cs) <- forced0, Just c <- [listToMaybe cs] ]
            forcedFields = map fst forced
            rest = [ f | f <- openFields, f `notElem` forcedFields ]
            -- The forced fields still obey the belt-and-braces check, so a rotten
            -- single candidate is dropped with a reason rather than offered.
            forcedOk =
              [ (f, c) | (f, c) <- forced, candidateStillValid inputs f c ]
            forcedBad = [ f | (f, c) <- forced, not (candidateStillValid inputs f c) ]
            forcedSkips = [ (f, InvalidCandidate) | f <- forcedBad ]
            forcedSuggsOk =
              [ (fieldName f, object [ "value" .= cValue c, "probability" .= (1.0 :: Double) ])
              | (f, c) <- forcedOk
              ]
        in case siDecision inputs of
          -- The model is only needed for what is left to choose between.
          _ | null rest ->
                pure (finish forcedSuggsOk forcedSkips Nothing)
          Nothing ->
            pure $ if null forcedSuggsOk
                     then nothingToSuggest NotConfigured
                     else finish forcedSuggsOk forcedSkips Nothing
          Just setup
            | FieldModel `elem` rest && null (siProviders inputs) ->
                pure (finish forcedSuggsOk forcedSkips (Just NoUsableProvider))
            | otherwise -> ask setup sets rest forcedSuggsOk forcedSkips
  where
    message = fromMaybe "" (textFieldOf "message" body)
    rawOpen = stringsOf "open" body

    -- The page's own statement that a field cannot take a guess (it holds an
    -- uploaded agent file). Only @agent@ has such a state today; the server has
    -- no way to know otherwise, which is why it is stated by the page.
    agentFileInUse =
      maybe False (not . T.null . T.strip) (textFieldOf "agent" known)

    mKnownRepo = T.strip <$> textFieldOf "repo" known
    known = fromMaybe Null (fieldOf "known" body)

    ask setup sets openFields forcedSuggs forcedSkips = do
      let -- A choice question needs 2 to 26 options (the endpoint's own limit,
          -- design §6/§9). A field with ONE candidate is filled above, not asked;
          -- a field with none contributes no question at all.
          plan =
            [ (f, key, cs)
            | f <- openFields
            , not (f == FieldAgent && agentFileInUse)
            , let cs = candidatesOf sets f
            , length cs >= 2
            , key <- maybeToListText (mkQuestionKey (fieldName f))
            ]
          questions =
            [ ChoiceQ key (instructionsFor f) (optionsOf cs)
            | (f, key, cs) <- plan
            ]
          state = object
            [ "message" .= message
              -- The only session data that leaves the process, and an
              -- allow-list: never a raw 'SessionMeta'.
            , "recent"  .= recentPayload (siSessions inputs)
            ]
      if null questions
        then pure (finish forcedSuggs (forcedSkips <> preSkips) Nothing)
        else do
          answered <- siAskDecision inputs (dsApiKey setup) state questions
          pure $ case answered of
            -- A failed model call must not throw away a field that needed no
            -- model at all: the forced answer still stands, and the reason is
            -- reported only when there is nothing to show.
            Left err ->
              if null forcedSuggs
                then nothingToSuggest (whyOfError err)
                else finish forcedSuggs (forcedSkips <> preSkips) Nothing
            Right answers ->
              let gated =
                    [ (f, gatedField (dsThreshold setup) inputs answers f key cs)
                    | (f, key, cs) <- plan
                    ]
                  suggs = [ (fieldName f, v) | (f, Just (Right (v, _))) <- gated ]
                  skips =
                    forcedSkips
                      <> preSkips
                      <> [ (f, r) | (f, Just (Left r)) <- gated ]
              in finish (forcedSuggs <> suggs) skips Nothing
      where
        preSkips =
          [ (FieldMachine, OnlyOneMachine)
          | FieldMachine `elem` openFields
          , null (csMachine (candidateSets message mKnownRepo inputs))
          ]
            <> [ (FieldAgent, NoControl)
               | FieldAgent `elem` openFields
               , agentFileInUse
               ]

-- | Build the four candidate sets for this request.
candidateSets :: Text -> Maybe Text -> SuggestInputs -> CandidateSets
candidateSets message mKnownRepo inputs = CandidateSets
  { csRepo = trimTo repoCap
      (rankCandidates registered message
        (repoCandidates registered history (siSessions inputs)))
  , csAgent = trimTo agentCap
      (rankCandidates [] message (agentCandidates (siAgentDefs inputs)))
  , csModel = trimTo modelCap
      (rankCandidates [] message
        (modelCandidates narrowed (usCustomModels (siUiState inputs))))
  , csMachine = trimTo machineCap
      (rankCandidates [] message (machineCandidates (siMachines inputs)))
  }
  where
    registered = siRegisteredRepos inputs
    history = usRepoHistory (siUiState inputs)

    -- @known.repo@ narrows model candidacy to that repository's last-used
    -- provider, read from the session corpus. The one narrowing the page can
    -- supply today; when it does not apply the whole set is offered.
    narrowed = case mKnownRepo of
      Nothing -> siProviders inputs
      Just repo
        | T.null repo -> siProviders inputs
        | otherwise -> case providerForRepo repo (siSessions inputs) of
            Nothing -> siProviders inputs
            Just p  -> [ pair | pair@(name, _) <- siProviders inputs, name == p ]

-- | The provider the most recent session that used this repository ran on.
providerForRepo :: Text -> [SessionMeta] -> Maybe Text
providerForRepo repo sessions = case matches of
  (s : _) -> Just (smProvider s)
  []      -> Nothing
  where
    matches =
      [ s | s <- sessions, maybe False ((== repo) . T.strip) (smRepoUrl s) ]

candidatesOf :: CandidateSets -> Field -> [Candidate]
candidatesOf sets = \case
  FieldRepo    -> csRepo sets
  FieldAgent   -> csAgent sets
  FieldModel   -> csModel sets
  FieldMachine -> csMachine sets

-- | Turn a field's candidates into the option list the endpoint sees. Every key
-- is one we minted, so the answer is a selection from our own set.
optionsOf :: [Candidate] -> [(OptionKey, Text)]
optionsOf cs =
  [ (key, cLabel c)
  | c <- cs
  , key <- maybeToList (eitherToMaybe' (mkOptionKey (cKey c)))
  ]

-- | Seal-authored instructions. No part of the request is interpolated, so
-- nothing the person typed can steer the question text.
instructionsFor :: Field -> Text
instructionsFor = \case
  FieldRepo    -> "Which repository does this message most likely belong to?"
  FieldAgent   -> "Which agent definition does this message best suit?"
  FieldModel   -> "Which provider and model does this message best suit?"
  FieldMachine -> "On which machine should this run?"

-- | One field's outcome: the suggestion (with its probability) or the reason it
-- got none.
gatedField
  :: Double -> SuggestInputs -> Map QuestionKey Answer -> Field -> QuestionKey
  -> [Candidate] -> Maybe (Either SkipReason (Value, Double))
gatedField threshold inputs answers field key cs = case Map.lookup key answers of
  Nothing -> Nothing
  Just (ChosenOption chosen probabilities _) ->
    case matchingCandidate chosen of
      Nothing -> Nothing
        -- The structural gate ('Seal.Providers.Decision.decodeAnswers') has
        -- already refused an option key we did not supply, so reaching here
        -- means an internal disagreement, not an endpoint attack: propose
        -- nothing rather than inventing a value.
      Just c ->
        case Map.lookup chosen probabilities of
          Nothing -> Just (Left BelowThreshold)
          Just p
            | p < threshold -> Just (Left BelowThreshold)
            | not (candidateStillValid inputs field c) ->
                Just (Left InvalidCandidate)
            | otherwise ->
                Just (Right (object ["value" .= cValue c, "probability" .= p], p))
  where
    matchingCandidate chosen =
      case [ c | c <- cs, eitherToMaybe' (mkOptionKey (cKey c)) == Just chosen ] of
        (c : _) -> Just c
        []      -> Nothing

-- | §7's belt-and-braces, applied to the /candidate/ at answer time — the half
-- that is not vacuous, because a stored candidate can have rotted since it was
-- collected. The value is read from the candidate record, never re-parsed from
-- the answer.
candidateStillValid :: SuggestInputs -> Field -> Candidate -> Bool
candidateStillValid inputs field c = case field of
  FieldRepo ->
    -- 'validateRepoUrl' accepts @https:\/\/user:token\@host\/repo@ (it checks
    -- only the scheme and shell metacharacters), so userinfo is checked
    -- separately: a URL whose authority still carries it is dropped.
    either (const False) (const True) (validateRepoUrl v)
      && stripUserinfo v == v
  FieldAgent -> either (const False) (const True) (mkAgentDefId v)
  FieldModel -> T.count "::" v == 1
  -- "in the resolved registry": the candidates came from there, so this re-reads
  -- the same source rather than trusting the record it is checking.
  FieldMachine -> v `elem` map cValue (machineCandidates (siMachines inputs))
  where
    v = cValue c

-- | A 'DecisionError' arm's whole-request reason. Every arm has one, so a
-- failing model call has a defined response: @200@ with @{}@ and a reason.
whyOfError :: DecisionError -> Why
whyOfError = \case
  DecisionNotConfigured -> NotConfigured
  DecisionUnreachable   -> ModelUnreachable
  DecisionRefused       -> ModelRefused
  DecisionUnreadable    -> Unreadable

-- | The answer for a request that proposed nothing.
nothingToSuggest :: Why -> Value
nothingToSuggest w = finish [] [] (Just w)

-- | The response object. @why@ appears only alongside an empty @suggestions@ —
-- a completed ask that came back under the threshold is explained per field.
finish :: [(Text, Value)] -> [(Field, SkipReason)] -> Maybe Why -> Value
finish suggs skips mWhy = object $
  [ "suggestions" .= object [ Key.fromText name .= v | (name, v) <- suggs ]
  , "skipped" .= object
      [ Key.fromText (fieldName f) .= skipReasonText r | (f, r) <- skips ]
  ]
    <> [ "why" .= whyText w | null suggs, w <- maybeToListValue mWhy ]

-- ---------------------------------------------------------------------------
-- Body reading
-- ---------------------------------------------------------------------------

-- | @open@'s field name → 'Field'. 'Nothing' for anything unrecognised, which
-- the caller turns into @bad-open@.
openFieldOf :: Text -> Maybe Field
openFieldOf = \case
  "repo"    -> Just FieldRepo
  "agent"   -> Just FieldAgent
  "model"   -> Just FieldModel
  "machine" -> Just FieldMachine
  _         -> Nothing

fieldOf :: Text -> Value -> Maybe Value
fieldOf name (Object o) = KeyMap.lookup (Key.fromText name) o
fieldOf _ _ = Nothing

textFieldOf :: Text -> Value -> Maybe Text
textFieldOf name v = case fieldOf name v of
  Just (String t) -> Just t
  _               -> Nothing

stringsOf :: Text -> Value -> [Text]
stringsOf name v = case fieldOf name v of
  Just (Array xs) -> [ t | String t <- toList xs ]
  _               -> []

maybeToListText :: Either a b -> [b]
maybeToListText = either (const []) pure

maybeToListValue :: Maybe a -> [a]
maybeToListValue = maybe [] pure

eitherToMaybe' :: Either a b -> Maybe b
eitherToMaybe' = either (const Nothing) Just
