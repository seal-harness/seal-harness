{-# LANGUAGE CPP #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE OverloadedStrings #-}
-- | The security-critical, boot-only configuration that lives in
-- @~\/.seal\/security.toml@ — a separate file from @config.toml@ (which holds
-- the agent/operator-tunable 'RuntimeConfig'). No opcode can reach this module.
--
-- It is re-read through exactly two narrow writers, both reachable from the
-- gateway and from the CLI:
--
-- * 'updateAccessControlSection' rewrites the @[access_control]@ table when the
--   operator enrolls a passkey, waives the requirement, or manages credentials
--   from the authenticated web UI. Its callback sees only
--   'AccessControlFileConfig'.
-- * 'updateVaultKeySection' records the three vault-key fields
--   (@vault_recipient@, @vault_identity@, @vault_key_type@) when a vault is
--   created from the web setup wizard. Its callback sees the current
--   'SecurityConfig' but may only return 'VaultKeyFields'.
--
-- Neither callback can express a change to the other's section, nor to
-- @untrusted_execution@: the type split (design §4 Approach E) keeps its
-- guarantee, and it is a compile error, not a convention. Both run under
-- 'securityWriteLock' and verify the re-encoded document before committing.
--
-- The file is therefore reachable from the HTTP gateway — but only through
-- those two writers, only on a loopback-origin-guarded route, and only behind
-- the passkey middleware (default-deny). Nothing here is an opcode surface.
--
-- Moving @untrusted_execution@ and the vault settings here means a future
-- @CONFIG_UPDATE@ opcode (which operates on 'RuntimeConfig') and the Gateway's
-- @updateRuntimeConfig@ caller physically cannot express a change to these
-- fields — the type split makes it a compile error (design §4 Approach E).
--
-- @[gateway]@ joined them for the same reason: its bind host and port decide
-- who can reach the agent, and its Origin allowlist and TLS paths decide how.
-- The two narrow writers below assert it unchanged across their round-trip, so
-- an enrollment or a vault-key write cannot move the listener either.
--
-- Every field is optional; a missing key decodes as 'Nothing' and a
-- 'Nothing' value is omitted from the encoded output.
module Seal.Config.Security
  ( SecurityConfig (..)
  , UntrustedExecFileConfig (..)
  , AccessControlFileConfig (..)
  , CredentialFileConfig (..)
  , accessControlCodec
  , credentialCodec
  , normalizeAccessControlTable
  , expandDottedKeys
  , fixNode
  , hasLegacyLayout
  , readLegacyCredentials
  , tomlKeyPaths
  , WriteMode (..)
  , ModeRaise
  , raiseMode
  , restoreMode
  , updateAccessControlSection
  , VaultKeyFields (..)
  , updateVaultKeySection
  , LocalExecutionRefusal (..)
  , updateAllowLocalhostSection
  , clearAccessControlSection
  , gatewayConfigFromSecurity
  , writeSecretFile
  , openUniqueTemp
  , securityWriteLock
  , defaultSecurityConfig
  , securityConfigCodec
  , loadSecurityConfig
  , decodeSecurityConfig
  , previewPortPresenceRefusal
  , documentGatewayPort
  , saveSecurityConfig
  , updateSecurityConfig
  , untrustedExecConfigFromSecurity
  , allowLocalhostFromSecurity
  ) where

import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (IOException, bracketOnError, try)
import Control.Monad (void)
import Data.ByteString qualified as BS
import Data.HashMap.Strict qualified as HashMap
import Data.Functor ((<&>))
import Data.List.NonEmpty qualified as NonEmpty
import Data.Maybe (fromMaybe, isNothing)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import System.Directory (doesFileExist, removeFile, renameFile)
import System.FilePath (takeDirectory, takeFileName)
import System.IO (Handle, hClose, openBinaryTempFile)
import System.IO.Unsafe (unsafePerformIO)
import System.Posix.Files (setFileMode)
import System.Posix.IO
  ( OpenFileFlags (creat, nofollow, trunc), OpenMode (WriteOnly), closeFd
  , defaultFileFlags, fdToHandle, openFd )
import Validation (Validation (..))

import Toml ((.=))
import Toml qualified

import Seal.Gateway.Config
  ( GatewayConfig, PartialGatewayConfig (..), defaultGatewayConfig, gatewayTableCodec
  , withGatewayDefaults )
import Seal.Tools.Exec.Untrusted (UntrustedExecConfig (..))

-- | The boot-only, agent-immutable security configuration. Carries the
-- @untrusted_execution@ section (remote-only enforcement) and the vault
-- settings. Loaded once at boot from @security.toml@; never passed to any
-- opcode or the Gateway.
data SecurityConfig = SecurityConfig
  { scVaultPath :: Maybe Text
    -- ^ Absolute path to the vault file (default: @~\/.seal\/config\/vault\/vault.age@).
  , scVaultRecipient :: Maybe Text
    -- ^ age public key: @age1…@ or @age1yubikey1…@.
  , scVaultIdentity :: Maybe Text
    -- ^ Path to the identity file under @keys\/@, or a user-supplied path.
  , scVaultUnlock :: Maybe Text
    -- ^ @\"startup\"@ | @\"on_demand\"@ | @\"per_access\"@.
  , scVaultKeyType :: Maybe Text
    -- ^ Display label: @\"x25519\"@ | @\"yubikey\"@ | @\"user\"@.
  , scUntrustedExec :: Maybe UntrustedExecFileConfig
    -- ^ Optional @[untrusted_execution]@ section. Absent means
    -- @allow_localhost = true@ (today's behaviour). Present without the
    -- key is a decode error — see 'UntrustedExecFileConfig'.
  , scAccessControl :: Maybe AccessControlFileConfig
    -- ^ Optional @[access_control]@ section. Absent means *unconfigured*: the
    -- gateway serves only the setup screen until the operator enrolls a
    -- passkey or explicitly waives (design §4). This is the ONE section the
    -- gateway may write, via 'updateAccessControlSection'.
  , scGateway :: Maybe PartialGatewayConfig
    -- ^ Optional @[gateway]@ section: bind host/port, the WS Origin allowlist,
    -- the static-dir override and the TLS settings. Boot-only and
    -- agent-immutable like the rest of this file — a bind address is not a
    -- setting to guess from, and no opcode or gateway config writer can
    -- express a change to it (the type split makes that a compile error).
    -- 'Seal.Gateway.Config.gatewayConfigFromSecurity' resolves it.
  } deriving stock (Eq, Show)

-- | The @[untrusted_execution]@ section.
--
-- __@allow_localhost@ replaces @mode@.__ The section carries exactly one
-- setting: whether @local@ — the harness machine itself — is a selectable
-- execution machine. The SSH coordinates that used to live in
-- @[untrusted_execution.remote]@ moved to @machines.toml@ as named machines,
-- which is what lets one session address more than one host.
--
-- __Two absences are different, and the difference is load-bearing.__
--
-- * the /whole section/ absent => @allow_localhost = true@. That is today's
--   behaviour and the frozen default ("an install with none of these files
--   keeps working exactly as it does today").
-- * the section /present without the key/ => a decode error.
--
-- Without the second rule a failed migration from the old shape would
-- silently downgrade a remote-only install to local execution: the old
-- @mode = \"remote\"@ and its @[remote]@ table are ignored by this codec, and
-- a permissive decoder would resolve the leftover section to the default
-- @True@. 'untrustedExecConfigCodec' reads @allow_localhost@ with a
-- /required/ codec, so a present-but-keyless section is a decode 'Failure'
-- the boot path reports.
--
-- A @Bool@ also closes a silent-coercion hole the old field had: it resolved
-- anything that was not literally @\"remote\"@ to local mode, so a typo
-- (@mode = \"remtoe\"@) quietly permitted local execution.
data UntrustedExecFileConfig = UntrustedExecFileConfig
  { uefcAllowLocalhost         :: !Bool
    -- ^ Whether @local@ is a selectable execution machine.
  , uefcLocalExecutionRecorded :: !Bool
    -- ^ The setup wizard's one-time record: this choice was made, once, and may
    -- not be changed from the web app again. Written only by
    -- 'updateAllowLocalhostSection'; absent in a hand-written section, which
    -- decodes as 'False' (not recorded).
  } deriving stock (Eq, Show)

-- | The @[access_control]@ section (design §4). @mode@ is @\"passkey\"@ or
-- @\"none\"@; the section being absent means *unconfigured*, which is not the
-- same as @none@ — unconfigured closes the API and shows the setup screen,
-- whereas @none@ is the operator's explicit waiver.
--
-- @origin@/@rp_id@ are only needed when the browser reaches the gateway
-- through a TLS reverse proxy; otherwise the origin is derived from
-- @[gateway]@ at boot ('Seal.Security.AccessControl.resolveAccessControl').
data AccessControlFileConfig = AccessControlFileConfig
  { acfcMode        :: Maybe Text
    -- ^ Optional. Absent means "passkey" when credentials are present and
    -- "unconfigured" otherwise. Only @\"none\"@ can open the gateway, and it
    -- has to be written out — an open gateway is never inferred.
  , acfcOrigin      :: Maybe Text
  , acfcRpId        :: Maybe Text
  } deriving stock (Eq, Show)

-- | One @[access_control.credentials.\<id\>]@ table.
data CredentialFileConfig = CredentialFileConfig
  { cfcPublicKey :: Text
    -- ^ Base64url of the 64-byte uncompressed @x || y@ P-256 point.
  , cfcSignCount :: Int
  , cfcLabel     :: Text
  , cfcCreatedAt :: Text
    -- ^ ISO-8601. Kept as text here and parsed on resolution, so a malformed
    -- value is a boot-time error rather than a decode-time surprise.
  , cfcRpId      :: Text
  , cfcAddedVia  :: Maybe Text
    -- ^ How the credential was enrolled: @\"cli_token\"@ | @\"cli_window\"@ |
    -- @\"assertion\"@ | @\"legacy\"@. Shares its vocabulary with the grant's
    -- @minted_via@ plus @legacy@. Absent or unrecognised reads as
    -- @\"legacy\"@ — the safe label, since it claims nothing about the
    -- authority that created the credential.
  } deriving stock (Eq, Show)

-- | Bidirectional codec for the @[access_control]@ section.
accessControlCodec :: Toml.TomlCodec AccessControlFileConfig
accessControlCodec = AccessControlFileConfig
  <$> Toml.dioptional (Toml.text "mode") .= acfcMode
  <*> Toml.dioptional (Toml.text "origin") .= acfcOrigin
  <*> Toml.dioptional (Toml.text "rp_id") .= acfcRpId

-- | Codec for one credential table.
credentialCodec :: Toml.TomlCodec CredentialFileConfig
credentialCodec = CredentialFileConfig
  <$> Toml.text "public_key" .= cfcPublicKey
  <*> Toml.int "sign_count" .= cfcSignCount
  <*> Toml.text "label" .= cfcLabel
  <*> Toml.text "created_at" .= cfcCreatedAt
  <*> Toml.text "rp_id" .= cfcRpId
  <*> Toml.dioptional (Toml.text "added_via") .= cfcAddedVia

-- | Every /value-bearing/ key path in a parsed document, as a list of pieces.
--
-- Table nodes are deliberately not emitted on their own. A table is a prefix
-- of the paths underneath it, and whether it appears as a node or as a prefix
-- depends only on spelling — a header or a dotted key. Emitting both would
-- make "the document's data" mean two different things, and a rewrite that
-- normalises a dotted key into a header would look like damage.
--
-- The three shapes tomland produces all have to be walked, or a path
-- comparison silently misses one of them:
--
-- * an explicit table header — a prefix-tree 'Toml.Branch' whose prefix /is/
--   the path;
-- * a table's own keys — a 'Toml.TOML' payload reached through a
--   'Toml.Branch' or 'Toml.Leaf';
-- * a /dotted key/ — which tomland does NOT expand into nested tables. It
--   keeps the whole path in one 'Toml.tomlPairs' key, so
--   @credentials.\<id\>.public_key@ under @[access_control]@ arrives as the
--   single pair key @(\"credentials\" :| [\"\<id\>\",\"public_key\"])@ and no
--   prefix tree ever holds a @credentials@ node. This is why the check below
--   cannot be a codec.
tomlKeyPaths :: Toml.TOML -> [[Toml.Piece]]
tomlKeyPaths = go []
  where
    go prefix toml =
         [ prefix <> keyPieces key
         | key <- HashMap.keys (Toml.tomlPairs toml) ]
      <> concatMap nodePaths (HashMap.elems (Toml.tomlTables toml))

    -- A node's own prefix is the authoritative absolute path: an implicit
    -- table header arrives as one multi-piece prefix under a single-piece
    -- map key, so the map key alone loses path segments.
    nodePaths tree = case tree of
      Toml.Branch pref mValue children ->
           maybe [] (go (keyPieces pref)) mValue
        <> concatMap nodePaths (HashMap.elems children)
      Toml.Leaf pref value -> go (keyPieces pref) value

keyPieces :: Toml.Key -> [Toml.Piece]
keyPieces = NonEmpty.toList . Toml.unKey

-- | Expand dotted keys into nested tables.
--
-- tomland keeps a dotted key as one flat pair whose key carries the whole
-- path: @untrusted_execution.mode = \"local\"@ becomes
-- @(\"untrusted_execution\" :| [\"mode\"], …)@ in 'Toml.tomlPairs', and no
-- @untrusted_execution@ node exists anywhere in the prefix tree. A codec looks
-- up tables, so it finds nothing, decodes the section as absent — and the next
-- write drops it. Silently: the document still parses, so nothing reports it.
--
-- Expanding first makes the document look the way the codec expects, so both
-- spellings decode and re-encode identically. (tomland's own
-- 'Toml.Type.TOML.insertKeyAnyVal' does not help: it stores the value at the
-- full multi-piece key, which is exactly where it already was. The nesting has
-- to be built.)
expandDottedKeys :: Toml.TOML -> Toml.TOML
expandDottedKeys toml = foldl' insert base dottedPaths
  where
    pairs       = HashMap.toList (Toml.tomlPairs toml)
    dottedPaths = [(keyPieces key, value) | (key, value) <- pairs, isDotted key]
    base = toml
      { Toml.tomlPairs  = HashMap.fromList
          [(key, value) | (key, value) <- pairs, not (isDotted key)]
      , Toml.tomlTables = fmap expandNode (Toml.tomlTables toml)
      }
    insert acc (pieces, value) = insertDotted pieces value acc
    isDotted key = case keyPieces key of
      _ : _ : _ -> True
      _         -> False

    expandNode node = case node of
      Toml.Branch pref mValue children ->
        Toml.Branch pref (fmap expandDottedKeys mValue) (fmap expandNode children)
      Toml.Leaf pref value -> Toml.Leaf pref (expandDottedKeys value)

    -- Insert the value at the dotted path, creating the intermediate tables as
    -- explicit 'Toml.Leaf' nodes — the form 'Toml.table' and 'Toml.tableMap'
    -- look up. The payload type is tomland's GADT-indexed 'Toml.Value', so it
    -- is inferred rather than named.
    insertDotted [] _ target = target
    insertDotted (piece : rest) value target = case rest of
      [] -> target { Toml.tomlPairs = HashMap.insert (piece Toml.:|| []) value
                                            (Toml.tomlPairs target) }
      _  -> target
        { Toml.tomlTables = HashMap.insert piece
            (Toml.Leaf (piece Toml.:|| []) (insertDotted rest value (nodeValue existing)))
            (Toml.tomlTables target) }
      where
        existing = HashMap.lookupDefault (Toml.Leaf (piece Toml.:|| []) mempty) piece
                     (Toml.tomlTables target)

    -- A node's own payload with any child nodes folded into it: the canonical
    -- explicit form, and the one 'fixNode' produces.
    nodeValue node = case node of
      Toml.Leaf _ value -> value
      Toml.Branch _ mValue children ->
        maybe mempty (\value -> value { Toml.tomlTables = children }) mValue

-- | Everything 'loadSecurityConfig' does to a parsed document before decoding.
normalizeSecurityToml :: Toml.TOML -> Toml.TOML
normalizeSecurityToml = normalizeAccessControlTable . expandDottedKeys

-- | The pre-split @[access_control]@ shape, read back only by
-- @migrate-credentials@.
--
-- Detection ('hasLegacyLayout') walks key paths because no codec can see the
-- dotted-key spelling. /Reading/ is different: 'normalizeSecurityToml' expands
-- dotted keys into nodes first, so by the time this codec runs both spellings
-- look the same and a codec is the right tool.
newtype LegacyAccessControlFileConfig = LegacyAccessControlFileConfig
  { lacfcCredentials :: Map Text CredentialFileConfig
  } deriving stock (Eq, Show)

legacyAccessControlCodec :: Toml.TomlCodec LegacyAccessControlFileConfig
legacyAccessControlCodec = LegacyAccessControlFileConfig
  <$> Toml.tableMap Toml._KeyText (Toml.table credentialCodec) "credentials"
        .= lacfcCredentials

-- | Read the credential tables that still live in a pre-split @security.toml@.
--
-- An absent section is an empty map, not an error: that is the idempotent case.
-- A document that does not parse is an error, because the caller is about to
-- rewrite it and must not do so on a guess.
readLegacyCredentials :: Text -> Either Text (Map Text CredentialFileConfig)
readLegacyCredentials raw = case Toml.parse raw of
  Left err -> Left (Toml.unTomlParseError err)
  Right toml -> case Toml.runTomlCodec legacySectionCodec
                     (normalizeSecurityToml toml) of
    Success Nothing          -> Right Map.empty
    Success (Just section)   -> Right (lacfcCredentials section)
    Failure errs             -> Left (Toml.prettyTomlDecodeErrors errs)

legacySectionCodec :: Toml.TomlCodec (Maybe LegacyAccessControlFileConfig)
legacySectionCodec = Toml.dioptional (Toml.table legacyAccessControlCodec "access_control")

-- | Does this raw @security.toml@ still carry the pre-split credential tables?
--
-- Once the store moved to @credentials.toml@, a write that rewrites
-- @security.toml@ without noticing the old tables would drop every credential —
-- silently, on a document whose next boot then reads as unconfigured.
--
-- Detection walks the parsed key paths, it does not grep the text. A substring
-- scan for @[access_control.credentials.@ misses the dotted-key spelling of the
-- same document (@[access_control]@ plus @credentials.\<id\>.public_key = …@),
-- and — as 'tomlKeyPaths' explains — so does anything that goes through the
-- prefix tree, which is why this is not a codec either.
--
-- An unparseable document answers 'False': it is refused earlier, as
-- @BrSecurityUnparseable@, so it can never reach the writer this guard protects.
--
-- Detection is not reading. Decoding the credentials back out for
-- @migrate-credentials@ is a separate concern, and it must handle the
-- dotted-key spelling too: 'normalizeAccessControlTable' only makes
-- /prefix-tree/ nodes explicit, so a dotted-key file currently decodes to an
-- empty credential map. A migration that reads through the codec alone would
-- therefore move nothing and then report success.
hasLegacyLayout :: Text -> Bool
hasLegacyLayout raw = case Toml.parse raw of
  Left _     -> False
  Right toml -> any isCredentialPath (tomlKeyPaths toml)
  where
    isCredentialPath (p1 : p2 : _) = p1 == "access_control" && p2 == "credentials"
    isCredentialPath _             = False

-- | Make the implicit @access_control@ node explicit before decoding.
--
-- tomland's 'Toml.tableMap' looks the section up under its @[access_control]@
-- header, so an idiomatic hand-written file containing only
-- @[access_control.credentials.\<id\>]@ sub-tables decodes as an EMPTY map
-- (learnings 2026-08-02 §4). Mirrors
-- 'Seal.SourceControl.Repo.normalizeReposTable'.
normalizeAccessControlTable :: Toml.TOML -> Toml.TOML
normalizeAccessControlTable t =
  t { Toml.tomlTables = HashMap.adjust fixAccessControl "access_control" (Toml.tomlTables t) }
  where
    -- Two levels are implicit in an idiomatic file: `access_control` and the
    -- `credentials` table beneath it. Both must be made explicit, or the
    -- nested `Toml.tableMap` lookup silently yields an empty map and the
    -- operator's passkeys disappear.
    fixAccessControl tree = fixChildIn "credentials" (fixNode "access_control" tree)

    fixChildIn child tree = case tree of
      Toml.Branch pref mv children ->
        Toml.Branch pref mv (HashMap.adjust (fixNode child) child children)
      Toml.Leaf pref v ->
        Toml.Leaf pref v { Toml.tomlTables =
                             HashMap.adjust (fixNode child) child (Toml.tomlTables v) }

-- | Collapse whatever implicit path the parser produced under @root@ into a
-- single explicit table node named @root@.
fixNode :: Toml.Piece -> Toml.PrefixTree Toml.TOML -> Toml.PrefixTree Toml.TOML
fixNode root tree = case tree of
  Toml.Branch pref Nothing children ->
    Toml.Leaf pref (mempty { Toml.tomlTables = children })
  Toml.Branch _ (Just _) _ -> tree
  Toml.Leaf (_ Toml.:|| []) _ -> tree
  Toml.Leaf (_ Toml.:|| (p : ps)) v ->
    Toml.Leaf (root Toml.:|| [])
      (mempty { Toml.tomlTables = Toml.single (p Toml.:|| ps) v })

-- | Starting state: all fields absent.
defaultSecurityConfig :: SecurityConfig
defaultSecurityConfig = SecurityConfig
  { scVaultPath      = Nothing
  , scVaultRecipient = Nothing
  , scVaultIdentity  = Nothing
  , scVaultUnlock    = Nothing
  , scVaultKeyType   = Nothing
  , scUntrustedExec  = Nothing
  , scAccessControl  = Nothing
  , scGateway        = Nothing
  }

-- ---------------------------------------------------------------------------
-- Codec
-- ---------------------------------------------------------------------------

-- | Bidirectional tomland codec for 'SecurityConfig'.
securityConfigCodec :: Toml.TomlCodec SecurityConfig
securityConfigCodec = SecurityConfig
  <$> Toml.dioptional (Toml.text "vault_path")     .= scVaultPath
  <*> Toml.dioptional (Toml.text "vault_recipient") .= scVaultRecipient
  <*> Toml.dioptional (Toml.text "vault_identity")  .= scVaultIdentity
  <*> Toml.dioptional (Toml.text "vault_unlock")    .= scVaultUnlock
  <*> Toml.dioptional (Toml.text "vault_key_type")  .= scVaultKeyType
  <*> Toml.dioptional (Toml.table untrustedExecConfigCodec "untrusted_execution") .= scUntrustedExec
  <*> Toml.dioptional (Toml.table accessControlCodec "access_control")
        .= scAccessControl
  <*> gatewayTableCodec .= scGateway

-- | Bidirectional tomland codec for the @[untrusted_execution]@ section.
--
-- @allow_localhost@ is read with the *required* 'Toml.bool', not
-- 'Toml.dioptional', so a section that is present but carries no
-- @allow_localhost@ key is a decode failure rather than a default. The
-- section's own presence is still optional: the enclosing codec wraps this
-- one in 'Toml.dioptional', so an absent section yields 'Nothing' and the
-- default @True@ applies.
untrustedExecConfigCodec :: Toml.TomlCodec UntrustedExecFileConfig
untrustedExecConfigCodec =
  (\allow recorded -> UntrustedExecFileConfig allow (fromMaybe False recorded))
    <$> (Toml.bool "allow_localhost" .= uefcAllowLocalhost)
    <*> (Toml.dioptional (Toml.bool "local_execution_recorded")
           .= recordMarker)
  where
    -- The marker is written ONLY when it is set: absence means "not recorded",
    -- so a rewrite of an operator's document must not gain a line saying so.
    recordMarker mfc = if uefcLocalExecutionRecorded mfc then Just True else Nothing

-- ---------------------------------------------------------------------------
-- Public API
-- ---------------------------------------------------------------------------

-- | Load the security config file at @path@.
--
-- * File absent  → @Right 'defaultSecurityConfig'@
-- * Parse error  → @Left@ with the rendered tomland diagnostics
loadSecurityConfig :: FilePath -> IO (Either Text SecurityConfig)
loadSecurityConfig path = do
  exists <- doesFileExist path
  if not exists
    then pure (Right defaultSecurityConfig)
    else TIO.readFile path <&> decodeSecurityConfig

-- | Decode @security.toml@ from its text.
--
-- The I/O-free half of 'loadSecurityConfig', exported because the boot
-- preflight needs the document as text (for the legacy-layout check) /and/ the
-- decoded section at the same time, and reading the file twice could see two
-- different documents.
--
-- __Presence is checked separately from decoding, deliberately.__
-- @[untrusted_execution]@ is decoded by @'Toml.dioptional' . 'Toml.table'@, and
-- that combination reports a table whose /contents/ fail to decode as
-- @Nothing@ — indistinguishable from the table being absent. That collapse is
-- precisely the silent downgrade 'UntrustedExecFileConfig' exists to prevent: a
-- leftover @mode = "remote"@ section would decode to "absent", and absent
-- means @allow_localhost = true@. So a section that is present in the document
-- but did not decode is a hard error here, not a default.
decodeSecurityConfig :: Text -> Either Text SecurityConfig
decodeSecurityConfig contents = case Toml.parse contents of
  Left err   -> Left (Toml.unTomlParseError err)
  Right toml -> case Toml.runTomlCodec securityConfigCodec
                     (normalizeSecurityToml toml) of
    Failure errs -> Left (Toml.prettyTomlDecodeErrors errs)
    Success cfg
      | sectionPresent "untrusted_execution" toml && isNothing (scUntrustedExec cfg) ->
          Left (T.unlines
            [ "the [untrusted_execution] section is present but does not decode."
            , "It now carries allow_localhost = true | false, and nothing else:"
            , "  [untrusted_execution]"
            , "  allow_localhost = false"
            , "A section that still holds the retired mode = \"remote\" key is a"
            , "leftover from a failed migration. Refusing to boot rather than"
            , "assuming the default, because the default permits local execution."
            ])
      -- Any spelling of preview_port that is not a whole number refuses the
      -- document, even when another spelling decodes (the decoded value must
      -- not hide a bad one).
      | Just refusal <- previewPortPresenceRefusal toml -> Left refusal
      | otherwise -> Right cfg

-- | Refuse a @preview_port@ that is present in the document but is not a whole
-- number.
--
-- @Toml.dioptional@ demotes a type mismatch (@preview_port = "8444"@), a float
-- (@8444.5@) and any other value the integer codec cannot read to "absent", so
-- the check has to be at the AST level — the same reason
-- 'Seal.Config.File.contextSectionMalformed' walks the document itself. Every
-- spelling tomland accepts is considered: a bare top-level @preview_port@, a
-- @[gateway]@ table's @preview_port@, and a sub-table @[gateway.preview_port]@.
--
-- The fix line's @port + 1 (8444)@ is read from the same document's
-- @[gateway] port@ (else the default 8080), so the message needs no second
-- parameter. A @Nothing@ answer means the key is absent or is a whole number.
previewPortPresenceRefusal :: Toml.TOML -> Maybe Text
previewPortPresenceRefusal toml
  | null found = Nothing
  | all isWhole found = Nothing
  | otherwise = Just refusal
  where
    found = previewPortValues toml
    isWhole (Toml.AnyValue v) = case v of
      Toml.Integer _ -> True
      _              -> False
    refusal = "[gateway] preview_port must be a port between 1 and 65535, got "
      <> shownValue toml <> ".\n  Set [gateway] preview_port to a port"
      <> " between 1 and 65535, or " <> fixTail toml

-- | The @AnyValue@s written for @preview_port@, under every spelling.
previewPortValues :: Toml.TOML -> [Toml.AnyValue]
previewPortValues toml =
  [ pv | (key, pv) <- HashMap.toList (Toml.tomlPairs toml)
       , pieces key == ["preview_port"] || pieces key == ["gateway", "preview_port"] ]
  <> [ pv | (piece, node) <- HashMap.toList (Toml.tomlTables toml)
          , Toml.unPiece piece == "gateway"
          , Toml.Leaf _ leaf <- [node]
          , (key, pv) <- HashMap.toList (Toml.tomlPairs leaf)
          , pieces key == ["preview_port"] ]
  <> [ Toml.AnyValue (Toml.Bool False)
     | (piece, node) <- HashMap.toList (Toml.tomlTables toml)
     , Toml.unPiece piece == "gateway"
     , Toml.Branch _ _ children <- [node]
     , any (\(p, _) -> Toml.unPiece p == "preview_port") (HashMap.toList children) ]
  where
    pieces = map Toml.unPiece . NonEmpty.toList . Toml.unKey

-- | The offending value as the operator wrote it (never a bare @show@): the
-- first value that is not a whole number, since a whole number is not what
-- caused the refusal.
shownValue :: Toml.TOML -> Text
shownValue toml = case filter (not . isWhole) (previewPortValues toml) of
  (Toml.AnyValue v : _) -> case v of
    Toml.Text t  -> "\"" <> t <> "\""
    Toml.Integer i -> T.pack (show i)
    Toml.Double d -> T.pack (show d)
    _             -> "not a number"
  [] -> "not a number"
  where
    isWhole (Toml.AnyValue v) = case v of
      Toml.Integer _ -> True
      _              -> False

-- | The gateway port the fix line names: the document's own @[gateway] port@,
-- else the compiled-in default (8080).
documentGatewayPort :: Toml.TOML -> Int
documentGatewayPort toml = case gatewayPortValues of
  (Toml.AnyValue v : _) -> case v of
    Toml.Integer i -> fromIntegral i
    _              -> 8080
  [] -> 8080
  where
    gatewayPortValues =
      [ pv | (piece, node) <- HashMap.toList (Toml.tomlTables toml)
           , Toml.unPiece piece == "gateway"
           , Toml.Leaf _ leaf <- [node]
           , (key, pv) <- HashMap.toList (Toml.tomlPairs leaf)
           , pieces key == ["port"] ]
      <> [ pv | (key, pv) <- HashMap.toList (Toml.tomlPairs toml)
              , pieces key == ["gateway", "port"] ]
    pieces = map Toml.unPiece . NonEmpty.toList . Toml.unKey

fixTail :: Toml.TOML -> Text
fixTail toml
  | documentGatewayPort toml == 65535 = "remove the line to let the OS choose a port."
  | otherwise = "remove the line to use port + 1 ("
      <> T.pack (show (documentGatewayPort toml + 1)) <> ")."

-- | Is a top-level table of this name present in the parsed document?
--
-- Two shapes both mean "present", and neither alone is enough:
--
-- * /with keys/ — caught by walking the key paths, which also covers the dotted
--   spelling @untrusted_execution.allow_localhost = false@ that never produces a
--   prefix-tree node;
-- * /with no keys at all/ — a bare @[untrusted_execution]@ header produces a
--   prefix-tree node but no key paths, so the walk above misses it. That shape
--   is the dangerous one to miss: it decodes to @Nothing@ and would silently
--   permit local execution.
--
-- A commented-out block is neither, so it reads as absent — which is what the
-- shipped template needs.
sectionPresent :: Text -> Toml.TOML -> Bool
sectionPresent name toml =
  hasAKey || hasANode
  where
    hasAKey = any startsWithName (tomlKeyPaths toml)
    startsWithName pieces = case map Toml.unPiece pieces of
      (p : _) -> p == name
      []      -> False
    hasANode = HashMap.member (Toml.Piece name) (Toml.tomlTables toml)

-- | Whether a write is allowed to discard the pre-split credential tables.
--
-- A credential table in @security.toml@ is only ever a leftover from the
-- layout before credentials moved to @credentials.toml@, and rewriting the
-- document without migrating it first destroys it: the next boot then reads as
-- unconfigured and every enrolled passkey is gone. So the exemption is a
-- value, not a convention — the two callers that may pass 'DropCredentials'
-- are @migrate-credentials@ and @reset --yes@, both CLI-only and both
-- @--yes@-gated.
data WriteMode = PreserveCredentials | DropCredentials
  deriving stock (Eq, Show)

-- | Save @cfg@ to @path@ atomically.
--
-- The temp file is created with mode @0600@ at creation time (not chmod'ed
-- afterwards), so there is never a window in which the vault recipient or a
-- passkey public key is world-readable. It is then renamed over @path@, which
-- is atomic on every filesystem this project supports.
--
-- Every writer funnels through here, so this is where the credential-preserving
-- refusal lives. It reads the document /as it is on disk/, not the value being
-- written: the caller has already decoded it, and decoding is exactly what
-- loses a legacy table it does not understand.
saveSecurityConfig :: FilePath -> SecurityConfig -> WriteMode -> IO (Either Text ())
saveSecurityConfig path cfg mode = do
  refusal <- legacyCredentialRefusal path mode
  case refusal of
    Just err -> pure (Left err)
    Nothing  -> do
      let encoded = Toml.encode securityConfigCodec cfg
      outcome <- try (writeAtomicText path encoded) :: IO (Either IOException ())
      pure $ case outcome of
        Left err -> Left ("could not write " <> T.pack path <> ": "
                            <> T.pack (show err))
        Right () -> Right ()

-- | Open a unique temp file in @path@'s directory, at mode 0600.
--
-- 'openBinaryTempFile' is @mkstemp@-style: it creates with @O_CREAT|O_EXCL@ and
-- mode 0600, so a pre-created symlink or a colliding name makes the open fail
-- rather than being followed. That is why no separate @O_NOFOLLOW@ is needed.
-- Two writers targeting the same destination therefore never share a temp path.
openUniqueTemp :: FilePath -> IO (FilePath, Handle)
openUniqueTemp path =
  openBinaryTempFile (takeDirectory path) (takeFileName path <> ".tmp")

-- | Write UTF-8 bytes through a unique temp file and rename into place.
--
-- Binary mode is deliberate: 'openBinaryTempFile' returns a binary handle, and
-- encoding explicitly keeps non-ASCII paths/hosts from being written as latin1.
writeAtomicText :: FilePath -> Text -> IO ()
writeAtomicText path contents =
  bracketOnError (openUniqueTemp path) cleanup $ \(tmp, h) -> do
    BS.hPutStr h (TE.encodeUtf8 contents)
    hClose h
    setFileMode tmp 0o600
    renameFile tmp path
  where
    cleanup (tmp, h) = do
      ignoreIO (hClose h)
      ignoreIO (removeFile tmp)
    ignoreIO action = void (try action :: IO (Either IOException ()))

legacyCredentialRefusal :: FilePath -> WriteMode -> IO (Maybe Text)
legacyCredentialRefusal _    DropCredentials   = pure Nothing
legacyCredentialRefusal path PreserveCredentials = do
  exists <- doesFileExist path
  if not exists
    then pure Nothing
    else do
      raw <- TIO.readFile path
      pure $ if hasLegacyLayout raw
        then Just ("refusing to rewrite " <> T.pack path <> ": it still holds the "
                    <> "pre-split [access_control.credentials] tables. Run "
                    <> "`seal access-control migrate-credentials` first.")
        else Nothing

-- | Write a text file whose permissions are restricted from the moment it
-- exists: @0600@ is applied at creation (via @openFd@'s @creat@ mode) and again
-- afterwards to defeat a permissive umask, so there is never a window in which
-- the contents are world-readable. Used for @security.toml@ and for the
-- per-boot setup code.
writeSecretFile :: FilePath -> Text -> IO ()
writeSecretFile path contents =
  bracketOnError
    (openFd path WriteOnly defaultFileFlags
       { trunc = True, creat = Just 0o600, nofollow = True })
    closeFd
                 (\fd -> do
                     h <- fdToHandle fd
                     TIO.hPutStr h contents
                     hClose h
                     setFileMode path 0o600)

-- | Process-wide lock serializing security config writes (design V7).
--
-- Exported because the credential store shares it: a credential write and a
-- @security.toml@ write must not interleave (an enrollment raises the mode and
-- writes a credential as one operation — design §6.1). It is
-- /non-reentrant/: a caller that already holds it must use the unlocked
-- primitives, never a writer that takes it. 'Seal.Config.Credentials'\\'s
-- writers take it; nothing else may call them from inside it.
{-# NOINLINE securityWriteLock #-}
securityWriteLock :: MVar ()
securityWriteLock = unsafePerformIO (newMVar ())

-- | Load the security config at @path@, apply @f@, save. Propagates any load
-- error as @Left Text@ without writing. This is the admin/boot path (e.g.
-- @\/vault setup@); it is NEVER called by an opcode or the HTTP Gateway
-- (those operate on 'RuntimeConfig' and physically cannot reach
-- 'SecurityConfig' — design §4 E). Serialized behind 'securityWriteLock'
-- to prevent lost-update races (design V7).
updateSecurityConfig :: FilePath -> (SecurityConfig -> SecurityConfig) -> IO (Either Text ())
updateSecurityConfig path f = withMVar securityWriteLock $ \_ -> do
  result <- loadSecurityConfig path
  case result of
    Left err  -> pure (Left err)
    Right cfg -> saveSecurityConfig path (f cfg) PreserveCredentials

-- | One of the TWO narrow writers of @security.toml@ reachable from the
-- gateway (the other is 'updateVaultKeySection'; they deliberately cannot touch
-- each other's fields).
--
-- It loads the file, applies @f@ to the @[access_control]@ section alone, and
-- re-encodes. The callback's type is @AccessControlFileConfig ->
-- AccessControlFileConfig@, so no value the gateway can build will ever name a
-- vault or @untrusted_execution@ field: rewriting those is a compile error,
-- exactly as the 'RuntimeConfig' split intends.
--
-- The write is verified before it is committed: the freshly encoded document
-- is decoded again and compared with the intended section, so a codec change
-- that silently drops a field surfaces as @Left@ instead of as data loss.
-- Serialized behind 'securityWriteLock' (the same lock the vault commands use
-- for lost-update protection).
updateAccessControlSection
  :: FilePath
  -> (AccessControlFileConfig -> AccessControlFileConfig)
  -> IO (Either Text AccessControlFileConfig)
updateAccessControlSection path f = withMVar securityWriteLock $ \_ -> do
  loaded <- loadSecurityConfig path
  case loaded of
    Left err -> pure (Left err)
    Right cfg -> do
      let updated = f (fromMaybe emptyAccessControl (scAccessControl cfg))
          newCfg = cfg { scAccessControl = Just updated }
          encoded = Toml.encode securityConfigCodec newCfg
      case reDecode encoded of
        Just roundTripped
          | scAccessControl roundTripped == Just updated
          , scGateway       roundTripped == scGateway cfg ->
              -- The section writer never discards credentials: enrollment
              -- moves them out, it does not drop them.
              fmap (>> Right updated)
                (saveSecurityConfig path newCfg PreserveCredentials)
        _ -> pure (Left "refusing to write security.toml: the encoded document does not round-trip the new [access_control] section")
  where
    reDecode encoded = case Toml.parse encoded of
      Left _     -> Nothing
      Right toml -> case Toml.runTomlCodec securityConfigCodec toml of
        Success c -> Just c
        Failure _ -> Nothing

-- | The vault-key triple, and nothing else. The gateway's setup wizard writes
-- exactly these three fields when it creates a vault.
data VaultKeyFields = VaultKeyFields
  { vkfRecipient :: !Text
    -- ^ age public key (@age1…@ \/ @age1yubikey1…@).
  , vkfIdentity  :: !FilePath
    -- ^ Absolute path to the identity file.
  , vkfKeyType   :: !Text
    -- ^ Display label: @"x25519"@ \/ @"yubikey"@ \/ @"user"@.
  } deriving stock (Eq, Show)

-- | The other narrow writer: the vault-key triple, and nothing else.
--
-- The callback sees the *current* config and returns either a rejection (which
-- is how the setup wizard refuses to overwrite a key that appeared between its
-- pre-check and this write — a compare-and-swap across processes, since the
-- read and the write happen inside 'securityWriteLock') or the triple to
-- record.
--
-- Like 'updateAccessControlSection' the write is verified before it is
-- committed: the encoded document is decoded again and compared, so a codec
-- change that silently drops a field surfaces as @Left@ instead of data loss.
-- The @[access_control]@ and @[untrusted_execution]@ sections are asserted
-- unchanged, so this writer cannot become a back door for them.
updateVaultKeySection
  :: FilePath
  -> (SecurityConfig -> Either e VaultKeyFields)
  -> IO (Either Text (Either e VaultKeyFields))
updateVaultKeySection path f = withMVar securityWriteLock $ \_ -> do
  loaded <- loadSecurityConfig path
  case loaded of
    Left err -> pure (Left err)
    Right cfg -> case f cfg of
      Left rejection -> pure (Right (Left rejection))
      Right fields -> do
        let newCfg = cfg
              { scVaultRecipient = Just (vkfRecipient fields)
              , scVaultIdentity  = Just (T.pack (vkfIdentity fields))
              , scVaultKeyType   = Just (vkfKeyType fields)
              }
            encoded = Toml.encode securityConfigCodec newCfg
        case reDecode encoded of
          Just roundTripped
            | scVaultRecipient roundTripped == scVaultRecipient newCfg
            , scVaultIdentity  roundTripped == scVaultIdentity newCfg
            , scVaultKeyType   roundTripped == scVaultKeyType newCfg
            , scAccessControl  roundTripped == scAccessControl cfg
            , scUntrustedExec  roundTripped == scUntrustedExec cfg
            , scGateway        roundTripped == scGateway cfg
            , scVaultPath      roundTripped == scVaultPath cfg
            , scVaultUnlock    roundTripped == scVaultUnlock cfg ->
                fmap (>> Right (Right fields))
                  (saveSecurityConfig path newCfg PreserveCredentials)
          _ -> pure (Left "refusing to write security.toml: the encoded document does not round-trip the new vault key fields")
  where
    reDecode encoded = case Toml.parse encoded of
      Left _     -> Nothing
      Right toml -> case Toml.runTomlCodec securityConfigCodec toml of
        Success c -> Just c
        Failure _ -> Nothing

-- | Why the setup wizard's one-time local-execution write was refused.
data LocalExecutionRefusal
  = LocalExecutionRecorded
    -- ^ The marker is already on disk: the choice was made once and cannot be
    -- changed from the web app again.
  deriving stock (Eq, Show)

-- | Record the setup wizard's one-time local-execution choice, and nothing
-- else. The mirror of 'updateVaultKeySection': the callback sees the CURRENT
-- config and either refuses ('Left') or returns the answer to record ('Right');
-- the check and the write are inside 'securityWriteLock', so two setup requests
-- cannot both pass the marker check.
--
-- Writes @allow_localhost@ and @local_execution_recorded = true@ together, so
-- the value and its once-only marker can never diverge. The re-decode asserts
-- the new section is exactly the intended one (an absent section would decode
-- as 'Nothing' and pass a weaker check) and that vault / access_control /
-- gateway are unchanged.
--
-- __The caller must hold no lock: this takes 'securityWriteLock' itself.__
updateAllowLocalhostSection
  :: FilePath
  -> (SecurityConfig -> Either LocalExecutionRefusal Bool)
  -> IO (Either Text (Either LocalExecutionRefusal Bool))
updateAllowLocalhostSection path f = withMVar securityWriteLock $ \_ -> do
  loaded <- loadSecurityConfig path
  case loaded of
    Left err -> pure (Left err)
    Right cfg -> case f cfg of
      Left refusal -> pure (Right (Left refusal))
      Right allow -> do
        let wanted = UntrustedExecFileConfig allow True
            newCfg = cfg { scUntrustedExec = Just wanted }
            encoded = Toml.encode securityConfigCodec newCfg
        case reDecode encoded of
          Just roundTripped
            | scUntrustedExec roundTripped == Just wanted
            , scAccessControl roundTripped == scAccessControl cfg
            , scGateway       roundTripped == scGateway cfg
            , scVaultPath     roundTripped == scVaultPath cfg
            , scVaultUnlock   roundTripped == scVaultUnlock cfg
            , scVaultRecipient roundTripped == scVaultRecipient cfg
            , scVaultIdentity roundTripped == scVaultIdentity cfg
            , scVaultKeyType  roundTripped == scVaultKeyType cfg ->
                fmap (>> Right (Right allow))
                  (saveSecurityConfig path newCfg PreserveCredentials)
          _ -> pure (Left "refusing to write security.toml: the encoded document does not round-trip the local-execution record")
  where
    reDecode encoded = case Toml.parse encoded of
      Left _     -> Nothing
      Right toml -> case Toml.runTomlCodec securityConfigCodec toml of
        Success c -> Just c
        Failure _ -> Nothing

-- | Remove the @[access_control]@ table entirely, returning the gateway to the
-- unconfigured state. Reachable only from the @seal access-control reset@ CLI
-- command (the human-driven path); no opcode and no HTTP route can call it.
clearAccessControlSection :: FilePath -> WriteMode -> IO (Either Text ())
clearAccessControlSection path mode = withMVar securityWriteLock $ \_ -> do
  loaded <- loadSecurityConfig path
  case loaded of
    Left err  -> pure (Left err)
    Right cfg -> saveSecurityConfig path (cfg { scAccessControl = Nothing }) mode

-- | Resolve the @[gateway]@ section to the 'GatewayConfig' the boot path and
-- the CLI consume. An absent section yields
-- 'Seal.Gateway.Config.defaultGatewayConfig' (loopback, port 8080); present
-- keys override it field by field.
gatewayConfigFromSecurity :: SecurityConfig -> GatewayConfig
gatewayConfigFromSecurity cfg =
  maybe defaultGatewayConfig withGatewayDefaults (scGateway cfg)

-- | The section a first write starts from when the file has none.
--
-- 'acfcMode' is deliberately 'Nothing', not @Just \"none\"@. Any write to a
-- section-less file would otherwise record an /implicit/ waiver, and invariant
-- 1 says absence never means off: an open gateway has to be written out by a
-- human. With 'Nothing', the write leaves the mode unstated, and boot resolves
-- it from whether credentials exist — @passkey@ if they do, @unconfigured@ if
-- they do not.
emptyAccessControl :: AccessControlFileConfig
emptyAccessControl = AccessControlFileConfig
  { acfcMode = Nothing
  , acfcOrigin = Nothing
  , acfcRpId = Nothing
  }

-- | Resolve the @[untrusted_execution]@ section to the typed
-- 'UntrustedExecConfig' the selector and the startup check consume.
--
-- __Total by construction.__ The old shape returned @Maybe@ because it packed
-- two unrelated answers into one value: "is local execution permitted" *and*
-- "what are the remote SSH coordinates". The coordinates now live in
-- @machines.toml@, so the only question left is the boolean — and a boolean
-- with a default always has an answer. That is what removes the @Maybe@ from
-- the ten call sites which used to branch on it, and with it the class of bug
-- where @Nothing@ meant three different things (section absent, local
-- permitted, and — under the hardened build — remote only).
--
-- See 'UntrustedExecFileConfig' for why an absent section and a
-- present-but-keyless section resolve differently.
untrustedExecConfigFromSecurity :: SecurityConfig -> UntrustedExecConfig
untrustedExecConfigFromSecurity cfg =
  UntrustedExecConfig
    { uecAllowLocalhost = case scUntrustedExec cfg of
        Nothing -> True
          -- An install with none of these files keeps working exactly as it
          -- does today: local execution permitted.
        Just section -> uefcAllowLocalhost section
    }

-- | Does this configuration permit @local@ as an execution machine? The one
-- projection every @allow_localhost@ consumer should use, so "permitted" has
-- a single definition.
allowLocalhostFromSecurity :: SecurityConfig -> Bool
allowLocalhostFromSecurity = uecAllowLocalhost . untrustedExecConfigFromSecurity

--------------------------------------------------------------------------------
-- The one-way mode writer (design §6.1)
--------------------------------------------------------------------------------

-- | What a mode raise needs in order to be undone.
--
-- The constructor is deliberately not exported. @RaisedFrom@ is the only value
-- 'restoreMode' accepts as proof that /this/ code path raised the mode, so a
-- caller cannot conjure one and lower the mode to @none@: the web path can turn
-- access control on, and cannot turn it off, as a type fact rather than a
-- convention. @AlreadyRaised@ restores nothing.
data ModeRaise
  = AlreadyRaised
  | RaisedFrom !(Maybe Text)
  deriving stock (Eq, Show)

-- | Raise @access_control.mode@ to @passkey@, remembering what it was.
--
-- __The caller must hold 'securityWriteLock'.__ It is not taken here because the
-- only caller that needs it ('Seal.Config.Credentials.enrollCredential') takes
-- it once around the raise /and/ the credential write, and the lock is
-- non-reentrant.
--
-- @mode@ is the only field this touches; origin, rp_id and @untrusted_execution@
-- are unreachable from here by construction.
raiseMode :: FilePath -> IO (Either Text ModeRaise)
raiseMode path = do
  loaded <- loadSecurityConfig path
  case loaded of
    Left err  -> pure (Left err)
    Right cfg -> do
      let section = fromMaybe emptyAccessControl (scAccessControl cfg)
      case acfcMode section of
        Just "passkey" -> pure (Right AlreadyRaised)
        previous -> do
          written <- saveSecurityConfig path
                       (cfg { scAccessControl = Just (section { acfcMode = Just "passkey" }) })
                       PreserveCredentials
          pure (RaisedFrom previous <$ written)

-- | Undo a raise — but only if the on-disk mode is still the @passkey@ the
-- raise wrote.
--
-- Compare-and-swap, not a blind write: if anything else moved the mode in the
-- meantime (an operator running @disable --yes@, another ceremony), restoring
-- would silently undo their decision. Leaving it alone is the safe direction —
-- the gateway stays closed and the operator can still enroll.
--
-- __The caller must hold 'securityWriteLock'.__
restoreMode :: FilePath -> ModeRaise -> IO (Either Text ())
restoreMode _ AlreadyRaised = pure (Right ())
restoreMode path (RaisedFrom previous) = do
  loaded <- loadSecurityConfig path
  case loaded of
    Left err  -> pure (Left err)
    Right cfg -> case scAccessControl cfg >>= acfcMode of
      Just "passkey" ->
        saveSecurityConfig path
          (cfg { scAccessControl =
                   fmap (\section -> section { acfcMode = previous }) (scAccessControl cfg) })
          PreserveCredentials
      _ -> pure (Right ())
