{-# LANGUAGE OverloadedStrings #-}
-- | The skill store backend. Disk is canonical: skills live as Markdown files
-- under @config\/skills\/\<id\>.md@ (frontmatter + body). 'markdownSkillBackend'
-- reads by enumerating the directory and writes by atomic file replace +
-- auto-commit to the config git repo. 'noneBackend' (in-memory) is kept for
-- tests.
--
-- The git repo is the versioning + audit layer; model-authored writes
-- (@SKILL_CREATE@ \/ @SKILL_UPDATE@, which are Trusted file writes) auto-commit.
-- Human file-drops are committed by the human via @git -C ~/.seal/config@.
--
-- The /workdir-scoped/ discovery backend (for @.skills\/@ discovery from
-- cloned repos) operates over the 'WorkdirFs' handle via
-- 'workdirSkillBackendFs' (§3.6) — every workspace read goes through the
-- single SafePath-confined chokepoint. The user store
-- ('markdownSkillBackend', the @~\/.seal\/config\/skills\/@ reads) stays
-- local-FS (§3.9): it constructs a local-arm 'WorkdirFs' ('userDirFs') so
-- the read helpers share the single confined code path while remaining
-- local-FS. Writes ('writeSkill'\/'deleteSkill') are local-FS by design
-- (the user store is the model's write target).
module Seal.Skills.Backend
  ( SkillBackend (..)
  , ResolveResult (..)
  , resolveSkillEntry
  , noneBackend
  , markdownSkillBackend
  , unionSkillBackend
  , workdirSkillBackend
  , listWorkdirSkills
  , listWorkdirSkillsSnap
  , staticSkillBackend
  , workdirSkillConventions
  , tripleUnionSkillBackend
  , encodeSkill
  , decodeSkill
  , listAgentSkillsDir
  , decodeAgentSkill
  , prefixWorkdirSkill
  , skillPath
  ) where
import Control.Monad (forM, forM_, (<=<))
import Data.Either (fromRight)
import Data.IORef
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (UTCTime (..))
import Data.Time.Calendar (fromGregorian)
import Data.Time.Clock (secondsToDiffTime)
import System.Directory
  ( createDirectoryIfMissing, doesFileExist
  , removeFile, renameFile )
import System.FilePath (takeDirectory, (</>), (<.>))
import System.Posix.Files (setFileMode)

import Seal.Core.GroupName (checkGroupName)
import Seal.Core.Types (mkSystemSessionId)
import Seal.Git.Repo (ConfigRepo, gitCommitAll)
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Skills.Codec (decodeSkill, encodeSkill)
import Seal.Skills.Builtins (builtinSkillMap)
import Seal.Skills.Types (Skill (..), SkillId (..), mkSkillId, skillIdText, bareSkillIdText, qualifiedSkillId, skillIdGroup)
import Seal.Store.Markdown (decodeDoc, fmLookup)
import Seal.Text.LineFile (maxScanBytes)
import Seal.Tools.Exec.Types (RemotePath, mkRemotePath, getRemotePath)
import Seal.Tools.Exec.WorkdirFs
  ( WorkdirFs (..)
  , WorkspaceSnapshot
  , mkLocalWorkdirFs
  , snapChildDirsAt, snapChildFilesAt, snapIsDirectoryAt, snapTopDirs
  , wfsSnapshot
  )
-- | The result of resolving a (possibly bare) skill id against a backend.
-- 'ResolveFound' is the normal case. 'ResolveAmbiguous' carries the
-- fully-qualified ids that matched a bare id, so the opcode handler can
-- surface them to the user. 'ResolveNotFound' means no skill matched at
-- any layer.
data ResolveResult a
  = ResolveFound a
  | ResolveAmbiguous [Text]
  | ResolveNotFound
  deriving stock (Eq, Show)

-- | Resolve a (possibly bare) skill id against a 'SkillBackend', with
-- ambiguity detection. First tries 'sbRead' (which handles fully-qualified
-- ids and the existing bare-id resolution in the union/triple-union
-- backends). If 'sbRead' returns 'Nothing', lists all skills and searches
-- for bare-id matches to distinguish "not found" from "ambiguous".
-- When multiple skills share the same bare id, returns 'ResolveAmbiguous'
-- with their fully-qualified ids so the caller can present them as
-- disambiguation options.
resolveSkillEntry :: SkillBackend -> SkillId -> IO (ResolveResult Skill)
resolveSkillEntry backend sid = do
  mSkill <- sbRead backend sid
  case mSkill of
    Just s  -> pure (ResolveFound s)
    Nothing -> do
      allSkills <- sbList backend
      let matches = [s | s <- allSkills, bareSkillIdText (skId s) == bareSkillIdText sid]
      case matches of
        []  -> pure ResolveNotFound
        [s] -> pure (ResolveFound s)
        ss  -> pure (ResolveAmbiguous (map (skillIdText . skId) ss))

data SkillBackend = SkillBackend
  { sbCreate :: Skill -> IO ()
  -- ^ Insert or replace a skill by id (writes the file + auto-commits).
  , sbRead   :: SkillId -> IO (Maybe Skill)
  -- ^ Fetch one skill by id (reads its file).
  , sbList   :: IO [Skill]
  -- ^ All skills, sorted by id (deterministic for tests + git diffs).
  , sbUpdate :: Skill -> IO ()
  -- ^ Update an existing skill (same as 'sbCreate' for both backends).
  , sbDelete :: SkillId -> IO ()
  -- ^ Remove a skill by id (delete the file + auto-commit; idempotent).
  }

-- | Resolve a 'SkillId' against a 'Map' of skills, handling both
-- fully-qualified ids (e.g. @core\/greet@) and bare ids (e.g. @greet@).
-- A FQ id is a direct key lookup. A bare id searches all skills whose
-- 'bareSkillIdText' matches; if exactly one matches, it is returned;
-- if zero or multiple match, 'Nothing' (ambiguous or absent). This makes
-- @sbRead (SkillId "greet")@ work when there is only one @greet@ across
-- all groups, while @sbRead (SkillId "core\/greet")@ always works
-- unambiguously.
resolveSkillId :: SkillId -> Map.Map SkillId Skill -> Maybe Skill
resolveSkillId sid m =
  case Map.lookup sid m of
    Just s  -> Just s
    Nothing -> case Map.lookup (stripUserPrefix sid) m of
      Just s  -> Just s
      Nothing ->
        case [ s | (sId, s) <- Map.toList m, bareSkillIdText sId == bareSkillIdText sid ] of
          [s] -> Just s
          _   -> Nothing

-- | The in-memory backend: a single 'IORef' over a 'Map'. Used by tests.
-- Kept as a fallback when no config repo is available.
noneBackend :: IO SkillBackend
noneBackend = do
  ref <- newIORef (Map.empty :: Map SkillId Skill)
  pure SkillBackend
    { sbCreate = \s -> modifyIORef' ref (Map.insert (skId s) s)
    , sbRead   = \sid -> do
        m <- readIORef ref
        pure (resolveSkillId sid m)
    , sbList   = Map.elems <$> readIORef ref
    , sbUpdate = \s -> modifyIORef' ref (Map.insert (skId s) s)
    , sbDelete = modifyIORef' ref . Map.delete
    }

-- | The Markdown backend. One file per skill under @dir@ (the @config/skills@
-- directory), either flat (@\<id\>.md@) or grouped (@\<group\>\/\<id\>.md@).
-- Writes are atomic (tmp → chmod 0600 → rename) and auto-committed to the
-- config git repo. Reads enumerate the directory (both layouts).
-- Malformed files are skipped (a partial write never breaks the list).
markdownSkillBackend :: FilePath -> ConfigRepo -> IO SkillBackend
markdownSkillBackend dir repo = pure SkillBackend
    { sbCreate = writeSkill dir repo
    , sbRead   = readSkillDisambig dir
    , sbList   = listSkills dir
    , sbUpdate = writeSkill dir repo
    , sbDelete = deleteSkill dir repo
    }

-- | A read-layer union of a user 'SkillBackend' (the on-disk
-- @~/.seal/config/skills/@ store) and the embedded built-in skills
-- ('Seal.Skills.Builtins.builtinSkills'). Reads check the user layer first
-- and fall back to the built-in; listing merges both, with the user copy
-- winning on id collisions (so a user override shadows the built-in).
-- Writes ('sbCreate'/'sbUpdate'/'sbDelete') go to the user layer only —
-- built-ins are immutable from the model's perspective.
--
-- This is what makes Seal self-contained: the @seal-usage@ orientation
-- skill is always present (shipped in the binary), and a user can override
-- it by dropping @~/.seal/config/skills/seal-usage.md@. After a Seal
-- upgrade, the user diffs their override against the new built-in (visible
-- via @sbList@) and merges manually — no forced overwrites, no staleness.
unionSkillBackend :: SkillBackend -> SkillBackend
unionSkillBackend user = SkillBackend
    { sbCreate = sbCreate user
    , sbRead   = \sid -> do
        mUser <- sbRead user sid
        case mUser of
          Just s  -> pure (Just s)
          Nothing -> pure (resolveSkillId sid builtinSkillMap)
    , sbList   = do
        userSkills <- sbList user
        let userMap = Map.fromList [(skId s, s) | s <- userSkills]
            merged = Map.union userMap builtinSkillMap
        pure (Map.elems merged)
    , sbUpdate = sbUpdate user
    , sbDelete = sbDelete user
    }

-- | The conventional skill directories a cloned repo may carry, checked in
-- order per repo. The first match per convention wins (a repo should only
-- use one). Top-level only — no recursion into the repo.
--
-- @.skills@ follows the [agentskills.io](https://agentskills.io)
-- specification: each subdirectory contains a @SKILL.md@ file with YAML
-- frontmatter (@name@, @description@) + Markdown body. The other
-- @.agents\/skills@ also uses the agentskills.io format (it is the skills
-- sub-directory of the [.agents Protocol](https://dotagentsprotocol.com)).
-- The other conventions use Seal's native flat/grouped @.md@ layout.
workdirSkillConventions :: [FilePath]
workdirSkillConventions = [ ".skills", ".agents/skills", ".seal/skills", ".claude/skills", "agents/skills" ]

-- | A local 'WorkdirFs' anchored at the user store's skills directory. The
-- read helpers ('listTopLevelSkills', 'listGroupedSkills', 'readAndStampGroup',
-- 'listSubdirs') operate over 'WorkdirFs'; the user store constructs a
-- local-arm 'WorkdirFs' at its @dir@ so the reads share the single confined
-- code path (§3.6) while remaining local-FS (§3.9). Mirrors
-- 'Seal.Agent.Def.Backend.userDirFs'.
userDirFs :: FilePath -> WorkdirFs
userDirFs dir = mkLocalWorkdirFs (WorkspaceRoot dir) maxScanBytes

-- | A read-only 'SkillBackend' that scans a session workdir for skills
-- shipped by cloned repositories. For each top-level directory in the
-- workdir (a cloned repo), it checks the conventional skill locations
-- (@.skills\/@, @.agents\/skills\/@, @.seal\/skills\/@,
-- @.claude\/skills\/@, @agents\/skills\/@)
-- and loads any skills there. The @.skills@ and @.agents\/skills@
-- conventions use the agentskills.io directory-based format
-- (@\<name\>\/SKILL.md@); the others
-- use Seal's native flat/grouped @.md@ layout.
--
-- This backend is /read-only/: 'sbCreate'/'sbUpdate'/'sbDelete' are no-ops
-- (repo-local skills are immutable from the model's perspective — the
-- model writes skills to its user store via 'SKILL_WRITE', never into a
-- cloned repo). 'sbRead' scans on every call (workdirs are small and the
-- catalog is built once per turn); a future optimization could cache per
-- session.
--
-- Within-workdir collisions (two repos ship a skill with the same id):
-- the alphabetically-first repo wins (deterministic; the operator can
-- control precedence by renaming a repo clone directory).
--
-- Every workspace read goes through the 'WorkdirFs' handle (symlink-escape
-- confinement — §3.8; single chokepoint, §3.6) and is size-capped at
-- 'maxScanBytes'.
workdirSkillBackend :: WorkdirFs -> IO SkillBackend
workdirSkillBackend fs = pure SkillBackend
    { sbCreate = \_ -> pure ()
    , sbRead   = \sid -> do
        skills <- listWorkdirSkills fs
        pure (resolveSkillId sid (Map.fromList [(skId s, s) | s <- skills]))
    , sbList   = listWorkdirSkills fs
    , sbUpdate = \_ -> pure ()
    , sbDelete = \_ -> pure ()
    }

-- | Enumerate every skill found under the conventional locations across
-- all top-level directories (cloned repos) in the workdir anchored at the
-- 'WorkdirFs'. The alphabetically-first repo wins on id collisions
-- (deterministic). Missing or empty workdirs yield @[]@.
--
-- For the @.skills@ and @.agents\/skills@ conventions, skills are loaded from the agentskills.io
-- directory format (each subdirectory contains a @SKILL.md@). For the
-- other conventions, skills are loaded from Seal's native flat/grouped
-- @.md@ layout.
--
-- /Round-trip economy/: all structural questions (which repos exist, which
-- convention dirs exist, which entries are dirs or files) are answered
-- from ONE 'wfsSnapshot' call; only file CONTENTS are read through
-- 'wfsReadFile' (the symlink-containment chokepoint). On @mode=remote@
-- this collapses a scan from one SSH round trip per probe to one round
-- trip + two calls per discovered skill file.
listWorkdirSkills :: WorkdirFs -> IO [Skill]
listWorkdirSkills fs = do
  eSnap <- wfsSnapshot fs
  case eSnap of
    -- Fail-soft-to-empty: a missing/stub/failing workdir yields no skills.
    Left _  -> pure []
    Right snap -> listWorkdirSkillsSnap snap fs

-- | 'listWorkdirSkills' over a caller-supplied snapshot — lets a consumer
-- (the discovery cache) fetch ONE workspace snapshot and serve both
-- scanners from it.
listWorkdirSkillsSnap :: WorkspaceSnapshot -> WorkdirFs -> IO [Skill]
listWorkdirSkillsSnap snap fs = do
  let repos = snapTopDirs snap
  perRepo <- forM repos $ \repo -> do
    raw <- concat <$> forM workdirSkillConventions (\conv -> do
      let convRp = repo <> "/" <> T.pack conv
      if not (snapIsDirectoryAt snap convRp)
        then pure []
        else if conv `elem` [".skills", ".agents/skills"]
               then do
                 -- agentskills.io format: <conv>/<name>/SKILL.md. The
                 -- SKILL.md existence check is folded into the read
                 -- (NotFound ⇒ skipped).
                 catMaybes <$> mapM (readAgentSkillDirect fs Nothing)
                                    (snapChildDirsAt snap convRp)
               else do
                 -- Seal native format: flat/grouped .md files
                 let flatMd =
                       [p | p <- snapChildFilesAt snap convRp
                          , ".md" `T.isSuffixOf` p]
                     groups = snapChildDirsAt snap convRp
                 flat <- mapM (\rel -> readAndStampGroup fs rel Nothing) flatMd
                 grouped <- forM groups $ \g ->
                   let gBase = snd (T.breakOnEnd "/" g)
                   in mapM (\rel -> readAndStampGroup fs rel (Just gBase))
                           [p | p <- snapChildFilesAt snap g
                              , ".md" `T.isSuffixOf` p]
                 pure (catMaybes (flat <> concat grouped)))
    -- Stamp each repo-local skill with a group derived from the repo
    -- directory name so the <available_skills> catalog groups them
    -- under a "<repo> project skills" heading.
    pure (mapMaybe (prefixWorkdirSkill repo . stampProjectGroup repo) raw)
  let merge m [] = m
      merge m (s:ss) = merge (Map.insertWith (\_new old -> old) (skId s) s m) ss
      merged = merge Map.empty (concat perRepo)
  pure (Map.elems merged)

-- | A read-only backend serving a PRE-COMPUTED skill list (the discovery
-- cache's point-in-time scan of the workdir). Mirrors
-- 'workdirSkillBackend''s semantics: reads from memory, writes/deletes are
-- no-ops (repo-local skills are immutable from the model's perspective).
staticSkillBackend :: [Skill] -> IO SkillBackend
staticSkillBackend skills = pure SkillBackend
  { sbCreate = \_ -> pure ()
  , sbRead   = \sid -> pure (resolveSkillId sid (Map.fromList [(skId s, s) | s <- skills]))
  , sbList   = pure skills
  , sbUpdate = \_ -> pure ()
  , sbDelete = \_ -> pure ()
  }

-- | Read one agentskills.io @\<dir\>\/SKILL.md@ skill by DIRECT read against
-- a 'WorkdirFs' anchored at the workspace root (no existence probe first —
-- 'WfsNotFound' ⇒ 'Nothing'). Mirrors 'readAgentSkillAt' minus the
-- separate does-file-exist round trip. @dirRel@ is the full workspace-
-- relative path of the skill directory.
readAgentSkillDirect :: WorkdirFs -> Maybe Text -> Text -> IO (Maybe Skill)
readAgentSkillDirect fs mGroup dirRel = do
  eContent <- wfsReadFile fs =<< rpOrDie (dirRel <> "/SKILL.md")
  case eContent of
    Left _   -> pure Nothing
    Right c -> pure (stampGroupDirect (decodeAgentSkillWithGroup mGroup c))
  where
    stampGroupDirect (Just s) =
      let s' = case skGroup s of
            Just _  -> s
            Nothing -> s { skGroup = mGroup }
      in Just s' { skId = qualifiedSkillId (skGroup s') (skId s') }
    stampGroupDirect Nothing = Nothing

-- | Stamp a repo-local skill's 'skGroup' with @"\<repo\> project skills"@
-- so the @\<available_skills\>@ catalog groups them under a per-repo
-- heading. A skill that already has a group (e.g. from the native grouped
-- layout) keeps its existing group — only ungrouped skills are stamped.
-- This mirrors how 'readAndStampGroup' fills 'skGroup' from the on-disk
-- directory for user-store skills.
stampProjectGroup :: Text -> Skill -> Skill
stampProjectGroup repo s = case skGroup s of
  Just g | not (T.null (T.strip g)) -> s
  _ -> s { skGroup = Just ("proj/" <> repo) }

-- | Prefix a workdir-discovered skill's id with @proj/<repo>/<id>@ so it
-- never collides with a user-store skill of the same name (mirrors the
-- agent-def pattern in 'Seal.Agent.Def.Backend.prefixWorkdirDef'). The
-- @--@ separator is charset-safe per 'isValidSkillId'. If the prefixed id
-- fails validation (e.g. the repo dir has a char outside the charset),
-- the skill is dropped ('Nothing' — fail-closed).
prefixWorkdirSkill :: Text -> Skill -> Maybe Skill
prefixWorkdirSkill repo s =
  let prefixedIdText = "proj/" <> repo <> "/" <> skillIdText (skId s)
  in case mkSkillId prefixedIdText of
       Left _ -> Nothing
       Right sid -> Just s { skId = sid }

-- | A three-way union of a workdir backend (repo-local skills), a user
-- backend, and the built-in skills. Workdir skill ids are namespaced
-- (@proj/<repo>/<id>@) so they never collide with user skills by design.
-- On id collisions between user and built-in, user shadows built-in.
-- Reads check workdir first, then user, then the built-in map. Listing
-- merges all three with the same precedence. Writes go to the /user/
-- backend only (repo and built-in skills are immutable from the model's
-- perspective).
--
-- This is the backend wired into per-turn prompt construction so the
-- @\<available_skills\>@ catalog and @SKILL_LOAD@ surface repo-local
-- skills discovered by 'SETUP_REPO' (and the user store, and built-ins).
tripleUnionSkillBackend :: SkillBackend -> SkillBackend -> SkillBackend
tripleUnionSkillBackend workdir user = SkillBackend
    { sbCreate = sbCreate user
    , sbRead   = \sid -> do
        mWd <- sbRead workdir sid
        case mWd of
          Just s  -> pure (Just s)
          Nothing -> do
            mUser <- sbRead user sid
            case mUser of
              Just s  -> pure (Just s)
              Nothing -> pure (resolveSkillId sid builtinSkillMap)
    , sbList   = do
        wdSkills <- sbList workdir
        userSkills <- sbList user
        let wdMap   = Map.fromList [(skId s, s) | s <- wdSkills]
            userMap = Map.fromList [(skId s, s) | s <- userSkills]
            merged = Map.union wdMap (Map.union userMap builtinSkillMap)
        pure (Map.elems merged)
    , sbUpdate = sbUpdate user
    , sbDelete = sbDelete user
    }

-- | The filename for a skill in the flat layout: @\<id\>.md@.
skillFile :: FilePath -> SkillId -> FilePath
skillFile dir sid = dir </> T.unpack (bareSkillIdText sid) <.> "md"

-- | The full path for a skill write, honoring its group. A grouped skill
-- lives at @\<root\>\/\<group\>\/\<id\>.md@; an ungrouped skill (or one
-- whose group is empty) lives at @\<root\>\/\<id\>.md@ (back-compat with
-- the flat layout). The group directory is created on write.
--
-- A group must be a plain name ('checkGroupName'); any other group is
-- refused with 'Left', never rewritten.
skillPath :: FilePath -> Skill -> Either Text FilePath
skillPath root skill = fmap (root </>) (skillRelPath skill)

-- | The skill's file relative to the skills folder (see 'skillPath').
skillRelPath :: Skill -> Either Text FilePath
skillRelPath skill =
  case T.strip <$> skGroup skill of
    Just g | not (T.null g) -> (T.unpack g </> base) <$ checkGroupName g
    _ -> Right base
  where
    base = T.unpack (bareSkillIdText (skId skill)) <.> "md"

-- | Write one skill to disk (atomic) and auto-commit. Honors 'skGroup':
-- a grouped skill is written under @\<root\>\/\<group\>\/\<id\>.md@ (the
-- group directory is created if absent); an ungrouped skill is written
-- flat at @\<root\>\/\<id\>.md@. The git commit path is relative to the
-- config repo root and encodes the group when present. Fails with an
-- 'IOError', writing nothing, when the group is not a plain name.
writeSkill :: FilePath -> ConfigRepo -> Skill -> IO ()
writeSkill root repo s = do
  relPath <- either (ioError . userError . T.unpack) pure (skillRelPath s)
  let path = root </> relPath
      tmp  = path <.> "tmp"
      parent = takeDirectory path
  createDirectoryIfMissing True parent
  TIO.writeFile tmp (encodeSkill s)
  setFileMode tmp 0o600
  renameFile tmp path
  let rel = "skills" </> relPath
  _ <- gitCommitAll repo rel ("seal: SKILL write " <> skillIdText (skId s))
  pure ()

-- | Read one skill by id. Probes, in order: the native grouped layout
-- (@\<group\>\/\<id\>.md@), the agentskills.io grouped layout
-- (@\<group\>\/\<id\>\/SKILL.md@), the native flat layout
-- (@\<id\>.md@), then the agentskills.io top-level layout
-- (@\<id\>\/SKILL.md@). Returns 'Nothing' if no file is found or every
-- candidate is malformed. The returned skill's 'skGroup' is filled from the
-- directory when the frontmatter omitted it (the common case), so a grouped
-- file reads back as grouped regardless of whether its frontmatter
-- redundantly declares a group.
--
-- The reads go through the 'WorkdirFs' handle (via 'userDirFs') so they
-- share the single confined code path (§3.6) while remaining local-FS.

-- | Strip the display-only @user/@ prefix from a 'SkillId' so it
-- resolves to the on-disk group/bare-id structure. The @user/@
-- namespace is added by the discovery layer ('readAndStampGroup',
-- 'readAgentSkillAt') for display consistency but is not part of
-- the on-disk directory layout.
stripUserPrefix :: SkillId -> SkillId
stripUserPrefix sid =
  let t = skillIdText sid
  in case T.stripPrefix "user/" t of
       Just rest | not (T.null rest) ->
         case mkSkillId rest of
           Right s  -> s
           Left _   -> sid
       _ -> sid

readSkill :: FilePath -> SkillId -> IO (Maybe Skill)
readSkill root sid0 = do
  let fs = userDirFs root
      -- Strip the display-only @user/@ prefix so the id resolves
      -- to the on-disk group/bare-id structure (e.g. @user/core/greet@
      -- → group=@core@, bare=@greet@).
      sid = stripUserPrefix sid0
      base = bareSkillIdText sid <> ".md"
      dir = bareSkillIdText sid
  -- If the id is fully-qualified (e.g. "core/greet"), narrow the
  -- group search to just that group. If the id is bare (e.g.
  -- "greet"), search all groups (disambiguation is done by the
  -- caller via sbRead — readSkill returns the first match, which
  -- may not be the intended one for a bare id with duplicates).
  groups <- listSubdirs fs
  let mFqGroup = skillIdGroup sid
      searchGroups = case mFqGroup of
        Just g  -> [g]
        Nothing -> groups
      nativeGrouped   = [ readAndStampGroup fs (g <> "/" <> base) (Just g) | g <- searchGroups ]
      agentGrouped    = [ readAgentSkillAt fs (g <> "/" <> dir) (Just g) | g <- searchGroups ]
      nativeFlat      = readAndStampGroup fs base Nothing
      agentTop        = readAgentSkillAt fs dir Nothing
  firstMatchM (nativeGrouped ++ agentGrouped ++ [nativeFlat, agentTop])

-- | Read one skill by id with disambiguation. For a fully-qualified id
-- (e.g. @core\/greet@), delegates directly to 'readSkill' (which narrows
-- the search to the specified group). For a bare id (e.g. @greet@), lists
-- all skills and returns the unique match if exactly one skill has that
-- bare id; returns 'Nothing' if zero or multiple skills match (ambiguous).
-- This is the 'sbRead' implementation for 'markdownSkillBackend'.
readSkillDisambig :: FilePath -> SkillId -> IO (Maybe Skill)
readSkillDisambig root sid
  | isJust (skillIdGroup sid) = readSkill root sid
  | otherwise = do
      allSkills <- listSkills root
      pure (resolveSkillId sid (Map.fromList [(skId s, s) | s <- allSkills]))

-- | Read a skill file at @\<anchor\>\/\<rel\>@ (via the 'WorkdirFs') and,
-- if it decodes, fill in 'skGroup' from the directory when the frontmatter
-- omitted one. @mGroup@ is the group implied by the file's location
-- ('Nothing' for the flat layout). @rel@ is a relative 'RemotePath' under
-- the 'WorkdirFs' anchor.
readAndStampGroup :: WorkdirFs -> Text -> Maybe Text -> IO (Maybe Skill)
readAndStampGroup fs rel mGroup = do
  eContent <- wfsReadFile fs =<< rpOrDie rel
  case eContent of
    Left _ -> pure Nothing
    Right content -> case decodeSkill content of
      Nothing -> pure Nothing
      Just s  -> pure (Just (qualifyAndStamp s))
  where
    qualifyAndStamp s =
      let s' = case skGroup s of
            Just _  -> s
            Nothing -> s { skGroup = mGroup }
      in s' { skId = qualifiedSkillId (Just "user") (qualifiedSkillId (skGroup s') (skId s')) }

-- | Enumerate the immediate sub-directories of the 'WorkdirFs' anchor
-- (non-recursive, no hidden dirs), sorted for deterministic output.
-- Returns the visible sub-directory names as 'Text' (suitable for building
-- relative 'RemotePath's). Missing anchor yields @[]@.
listSubdirs :: WorkdirFs -> IO [Text]
listSubdirs fs = do
  eEntries <- wfsListDirectory fs =<< rpOrDie "."
  let entries = fromRight [] eEntries
      visible = [e | e <- entries, not (T.isPrefixOf "." e)]
  filterM' (wfsDoesDirectoryExist fs <=< rpOrDie) (sortOn id visible)

-- | Like 'Control.Monad.filterM' but without the import (kept local to
-- avoid widening the module's import surface for one call site).
filterM' :: (a -> IO Bool) -> [a] -> IO [a]
filterM' _ []     = pure []
filterM' f (x:xs) = do
  ok <- f x
  rest <- filterM' f xs
  pure (if ok then x : rest else rest)

-- | Return the first 'Just' in a list of IO actions, short-circuiting.
firstMatchM :: [IO (Maybe a)] -> IO (Maybe a)
firstMatchM []       = pure Nothing
firstMatchM (a:as)   = do
  m <- a
  case m of
    Just x  -> pure (Just x)
    Nothing -> firstMatchM as

-- | Enumerate all skills in @dir@: top-level @.md@ files (flat layout,
-- back-compat) plus @.md@ files one directory down (grouped layout), plus
-- agentskills.io @\<name\>\/SKILL.md@ skills at both levels (top-level and
-- @\<group\>\/\<name\>\/SKILL.md@). Malformed files are skipped (a partial
-- write never breaks the list). Each skill's 'skGroup' is filled from its
-- directory when the frontmatter omitted one. Results are sorted by id for
-- deterministic output.
--
-- The reads go through the 'WorkdirFs' handle (via 'userDirFs') so they
-- share the single confined code path (§3.6) while remaining local-FS.
listSkills :: FilePath -> IO [Skill]
listSkills dir = do
  let fs = userDirFs dir
  topNative   <- listTopLevelSkills fs
  grouped     <- listGroupedSkills fs
  agentTop    <- listTopLevelAgentSkills fs
  agentGrouped <- listGroupedAgentSkills fs
  pure (sortOn (skillIdText . skId) (catMaybes (topNative ++ grouped ++ agentTop ++ agentGrouped)))

-- | Read the flat-layout skills: @.md@ files directly under the 'WorkdirFs'
-- anchor. Returns one 'Maybe Skill' per file (the outer list, not the inner
-- Maybe, is the collection; 'Nothing' marks a malformed file to be
-- 'catMaybes'-filtered).
listTopLevelSkills :: WorkdirFs -> IO [Maybe Skill]
listTopLevelSkills fs = do
  eEntries <- wfsListDirectory fs =<< rpOrDie "."
  let entries = fromRight [] eEntries
      mdFiles = [e | e <- entries, ".md" `T.isSuffixOf` e]
  forM mdFiles $ \e -> readAndStampGroup fs e Nothing

-- | Read the grouped-layout skills: for each subdirectory @g@, read the
-- @.md@ files under @g/@ and stamp 'skGroup' = @Just g@ when the
-- frontmatter omitted one. Results from all groups are concatenated.
listGroupedSkills :: WorkdirFs -> IO [Maybe Skill]
listGroupedSkills fs = do
  groups <- listSubdirs fs
  results <- forM groups $ \g -> do
    let subFs = reanchorFs fs g
    eEntries <- wfsListDirectory subFs =<< rpOrDie "."
    let entries = fromRight [] eEntries
        mdFiles = [e | e <- entries, ".md" `T.isSuffixOf` e]
    forM mdFiles $ \e -> readAndStampGroup fs (g <> "/" <> e) (Just g)
  pure (concat results)

-- | Read the agentskills.io skills at the top level: each immediate
-- subdirectory @\<name\>@ of the anchor that contains a @SKILL.md@. The
-- skill id comes from the @name@ frontmatter field (the spec requires it to
-- match the directory name); the group is 'Nothing' (top-level skills are
-- ungrouped, matching the flat native layout). Malformed skills are
-- skipped ('Nothing').
listTopLevelAgentSkills :: WorkdirFs -> IO [Maybe Skill]
listTopLevelAgentSkills fs = do
  subdirs <- listSubdirs fs
  forM subdirs $ \subdir -> readAgentSkillAt fs subdir Nothing

-- | Read the agentskills.io skills within Seal group directories: for each
-- group @g@, each immediate subdirectory @\<name\>@ under @g/@ that contains
-- a @SKILL.md@ is decoded and stamped with 'skGroup' = @'Just' g@ when the
-- frontmatter omitted one. Results from all groups are concatenated. This
-- composes the Seal grouped-layout convention with the agentskills.io
-- per-skill directory convention (@\<group\>\/\<name\>\/SKILL.md@).
listGroupedAgentSkills :: WorkdirFs -> IO [Maybe Skill]
listGroupedAgentSkills fs = do
  groups <- listSubdirs fs
  results <- forM groups $ \g -> do
    let subFs = reanchorFs fs g
    subdirs <- listSubdirs subFs
    forM subdirs $ \subdir -> readAgentSkillAt fs (g <> "/" <> subdir) (Just g)
  pure (concat results)

-- | Delete one skill file and auto-commit. Idempotent (no-op if the file is
-- absent). Exactly one file is removed: a group-qualified id (@core/greet@,
-- or the listing's @user/core/greet@) names the file in that group; the
-- listing's id for an ungrouped skill (@user/greet@) names the flat file; a
-- bare name (@greet@) is deleted only when exactly one file has it, and
-- otherwise nothing is deleted. Files are only chosen among the store's
-- real group directories.
--
-- This is a user-store /write/ operation: it stays on local 'FilePath'
-- ('removeFile', 'doesFileExist') — 'WorkdirFs' is a read-only discovery
-- handle. The group enumeration ('listSubdirs') goes through the
-- 'WorkdirFs' handle (via 'userDirFs') so the read path stays unified.
deleteSkill :: FilePath -> ConfigRepo -> SkillId -> IO ()
deleteSkill dir repo sid0 = do
  let fs = userDirFs dir
      sid = stripUserPrefix sid0
      base = T.unpack (bareSkillIdText sid) <.> "md"
      flatPath = skillFile dir sid
      groupedPath g = dir </> T.unpack g </> base
  groups <- listSubdirs fs
  candidates <- case skillIdGroup sid of
    Just g -> filterM' doesFileExist [ groupedPath g | g `elem` groups ]
    Nothing
      | sid /= sid0 -> filterM' doesFileExist [flatPath]
      | otherwise -> do
          found <- filterM' doesFileExist (map groupedPath groups ++ [flatPath])
          pure (case found of
                  [one] -> [one]
                  _     -> [])
  forM_ candidates $ \path -> do
    removeFile path
    let rel = "skills" </> fromMaybe base (stripRoot dir path)
    _ <- gitCommitAll repo rel ("seal: SKILL delete " <> skillIdText sid)
    pure ()
  where
    stripRoot r p =
      let r' = dropTrailingSlash r
          p' = dropTrailingSlash p
      in if r' `isPrefixPath` p'
           then Just (drop (length r' + 1) p')
           else Nothing
    dropTrailingSlash = reverse . dropWhile (== '/') . reverse
    isPrefixPath pre s = take (length pre) s == pre

----------------------------------------------------------------------------
-- agentskills.io format support
----------------------------------------------------------------------------

-- | Enumerate skills in agentskills.io directory format: each subdirectory
-- of the 'WorkdirFs' anchor contains a @SKILL.md@ file with YAML frontmatter
-- (@name@, @description@) + Markdown body. Returns one 'Maybe Skill' per
-- subdirectory ('Nothing' for malformed/missing @SKILL.md@). The skill id
-- is taken from the @name@ frontmatter field (which the spec requires to
-- match the parent directory name). The skill group is set to 'Nothing'
-- (agentskills.io has no group concept; the directory name IS the id).
listAgentSkillsDir :: WorkdirFs -> IO [Maybe Skill]
listAgentSkillsDir fs = do
  subdirs <- listSubdirs fs
  forM subdirs $ \subdir -> readAgentSkillAt fs subdir Nothing

-- | Read a @\<dir\>\/SKILL.md@ agentskills.io skill relative to a
-- 'WorkdirFs' anchor, decoding it and stamping 'skGroup' = @mGroup@ when
-- the frontmatter omitted one (mirrors 'readAndStampGroup' for the native
-- codec). Returns 'Nothing' when the subdirectory has no @SKILL.md@ or the
-- file fails to decode. Used by both the workdir scanner
-- ('listAgentSkillsDir') and the user-store auto-detection
-- ('listTopLevelAgentSkills' \/ 'listGroupedAgentSkills').
readAgentSkillAt :: WorkdirFs -> Text -> Maybe Text -> IO (Maybe Skill)
readAgentSkillAt fs dir mGroup = do
  let subFs = reanchorFs fs dir
  mdExists <- wfsDoesFileExist subFs =<< rpOrDie "SKILL.md"
  if not mdExists
    then pure Nothing
    else do
      eContent <- wfsReadFile subFs =<< rpOrDie "SKILL.md"
      case eContent of
        Left _   -> pure Nothing
        Right c -> pure (stampGroup (decodeAgentSkillWithGroup mGroup c))
  where
    stampGroup (Just s) =
      let s' = case skGroup s of
            Just _  -> s
            Nothing -> s { skGroup = mGroup }
      in Just s' { skId = qualifiedSkillId (Just "user") (qualifiedSkillId (skGroup s') (skId s')) }
    stampGroup Nothing = Nothing

-- | Decode an agentskills.io @SKILL.md@ file into a 'Skill'. The frontmatter
-- uses @name@ (required, maps to 'skId') and @description@ (required, maps to
-- 'skDescription'). The body after the frontmatter becomes 'skBody'.
-- Timestamps default to epoch zero (repo-local skills have no provenance
-- timestamps). The session is set to a system "manual" session (matching
-- the DirScheme agent def pattern). The 'skGroup' is set to the supplied
-- stamp ('Nothing' for a top-level agentskills.io skill; @'Just' g@ for one
-- discovered under a Seal group directory).
decodeAgentSkill :: Text -> Maybe Skill
decodeAgentSkill = decodeAgentSkillWithGroup Nothing

-- | The general form of 'decodeAgentSkill' that pre-stamps 'skGroup'. Used
-- internally so the user-store grouped scanner can fill the group from the
-- on-disk directory (mirroring 'readAndStampGroup' for the native codec).
decodeAgentSkillWithGroup :: Maybe Text -> Text -> Maybe Skill
decodeAgentSkillWithGroup mGroup content =
  case decodeDoc content of
    (fm, body) -> do
      nameT <- fmLookup "name" fm
      sid  <- either (const Nothing) Just (mkSkillId nameT)
      Just Skill
        { skId = sid
        , skDescription = fromMaybe "" (fmLookup "description" fm)
        , skBody = body
        , skGroup = mGroup
        , skCreatedAt = agentSkillEpoch
        , skUpdatedAt = agentSkillEpoch
        , skSession = mkSystemSessionId "manual"
        }
  where
    agentSkillEpoch = UTCTime (fromGregorian 1970 1 1) (secondsToDiffTime 0)

----------------------------------------------------------------------------
-- WorkdirFs re-anchoring + RemotePath helpers (internal)
----------------------------------------------------------------------------

-- | Produce a 'WorkdirFs' "view" anchored at a sub-directory of the original
-- anchor. Every 'wfs*' call on the re-anchored handle prepends @prefix@ to
-- the supplied 'RemotePath'. Works for both the local and remote arms (no
-- new constructor — pure record wrapper). The prefix is a relative path
-- (e.g. @"my-repo\/.skills"@); the join uses @\/@ as the separator.
-- (Mirrors 'Seal.Agent.Def.Workdir.reanchorFs'.)
reanchorFs :: WorkdirFs -> Text -> WorkdirFs
reanchorFs fs prefix = WorkdirFs
  { wfsReadFile            = wfsReadFile fs           <=< joinRp prefix
  , wfsDoesFileExist       = wfsDoesFileExist fs      <=< joinRp prefix
  , wfsDoesDirectoryExist  = wfsDoesDirectoryExist fs <=< joinRp prefix
  , wfsListDirectory       = wfsListDirectory fs      <=< joinRp prefix
  , wfsFileSize            = wfsFileSize fs           <=< joinRp prefix
  , wfsModificationTime    = wfsModificationTime fs   <=< joinRp prefix
  , wfsSnapshot            = wfsSnapshot fs
    -- ^ Whole-workspace: re-anchoring changes where relative reads land,
    -- never the snapshot's root-relative frame.
  }

-- | Join a prefix and a (possibly @"\. "@) relative 'RemotePath' into a single
-- 'RemotePath'. A @"\. "@ suffix collapses to the prefix (so re-anchoring at
-- @"\. "@ is the identity). Crashes on invalid input — the prefix/suffix
-- are internally generated from validated components, never user/LLM input.
joinRp :: Text -> RemotePath -> IO RemotePath
joinRp prefix rp' =
  let suffix = getRemotePath rp'
      joined
        | T.null prefix            = suffix
        | suffix == "."            = prefix
        | T.isPrefixOf "./" suffix = prefix <> "/" <> T.drop 2 suffix
        | otherwise                = prefix <> "/" <> suffix
  in case mkRemotePath joined of
       Right r  -> pure r
       Left err -> error ("joinRp: invalid remote path: " <> T.unpack err
                          <> ": " <> T.unpack joined)

-- | Construct a 'RemotePath', crashing on invalid input. Used only for
-- internally-generated, validated path components (never user/LLM input).
rpOrDie :: Text -> IO RemotePath
rpOrDie t = case mkRemotePath t of
  Right r  -> pure r
  Left err -> error ("rpOrDie: invalid remote path: " <> T.unpack err
                     <> ": " <> T.unpack t)
