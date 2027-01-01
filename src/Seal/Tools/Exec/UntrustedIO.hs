{-# LANGUAGE LambdaCase        #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Exec.UntrustedIO
  ( UntrustedIO (..)
  , WriteMode (..)
  , UntrustedErr (..)
  , renderUntrustedErr
  , mkLocalUntrustedIO
  , mkRemoteUntrustedIO
  , mkRemoteUntrustedIOFromRunner
  , mkRemoteUntrustedIOStub
  , mkRemoteUntrustedIOStubWithReason
  , lineWindowFromText
  , buildRgCmd
  , shellQuote
  , renderEnvPrefix
  , mergeEnv
  , logExecDebug
  , secretEnvKeys
  , redactEnv
  ) where

import Control.Exception (IOException, bracket, catch, try)
import Control.Monad (void)
import Data.ByteString qualified as BS
import Data.ByteString (ByteString)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, isJust, isNothing)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory
  ( canonicalizePath, createDirectoryIfMissing, getFileSize, removeFile
  , renameFile )
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath (isAbsolute, (</>))
import GHC.IO.Handle (hDuplicate)
import System.IO (Handle, hClose, hFileSize, openBinaryFile, IOMode (ReadMode))
import System.IO.Error (isAlreadyExistsError)
import System.Posix.Files
  ( getFileStatus, getSymbolicLinkStatus, isDirectory, isRegularFile )
import System.Posix.IO
  ( OpenFileFlags (..), OpenMode (..), createPipe, defaultFileFlags, fdToHandle
  , openFd )
import System.Process
  ( CreateProcess (..), StdStream (..), proc, waitForProcess
  )

import Seal.Attachment
  ( UploadName, attachmentBytesCeiling, uploadNameText, uploadRelPath, uploadsDir )
import Seal.Security.Path
  ( PathError (..), SafePath, WorkspaceRoot (..), getSafePath, mkSafePath
  , mkSafePathForWrite
  , mkSafePathRemote
  , mkSafePathAllowAbs, mkSafePathForWriteAllowAbs, mkSafePathRemoteAllowAbs
  )
import Seal.Logging.Global (globalLogIO)
import Seal.Text.LineFile
  ( LineWindow (..) )
import Seal.Tools.Args
  ( BinArg, BinName, SearchPattern, ShellCommand
  , mkShellCommand, textBinArg, textBinName, textSearchPattern, textShellCommand
  )
import Seal.Tools.Exec.Proc
  ( readToSink, withManagedProcess )
import Seal.Tools.OutputLog (OutputSink (..))
import Seal.Tools.Exec.Capture
  ( CaptureOutput (..), CaptureResult (..), CaptureRole (..), CaptureSpec (..)
  , ExecOutput (..), captureBaseName, emptyCaptureResult, noCapture
  , relativizeCapturePath, renderCapture, resolveToken )
import Seal.Tools.Exec.Remote
  ( RemoteRunner (..), runRemoteShell
  , runRemoteStdin, sshExecArgv, sshExecArgvForwarding
  )
import Seal.Tools.Exec.Types
  ( ExecError (..), RemotePath, SshConfig (..), getRemotePath
  , formatExitResult
  )

import Katip (Severity (..))
import Katip qualified as K (ls)

data UntrustedIO = UntrustedIO
  { uioReadFile    :: RemotePath -> Int -> IO (Either UntrustedErr LineWindow)

  , uioWriteFile   :: RemotePath -> Text -> WriteMode -> Int
                   -> IO (Either UntrustedErr Int)

  , uioPatchFile   :: RemotePath -> Text -> IO (Either UntrustedErr ())

  , uioShellExec   :: Maybe OutputSink -> ShellCommand -> Maybe RemotePath
                   -> IO (Either UntrustedErr Text)

  , uioBinExec     :: Maybe OutputSink -> CaptureSpec -> BinName -> [BinArg] -> Maybe RemotePath
                   -> IO (Either UntrustedErr ExecOutput)

  , uioProcessList :: Maybe OutputSink -> IO (Either UntrustedErr Text)

  , uioProcessKill :: Maybe OutputSink -> Int -> IO (Either UntrustedErr ())

  , uioSearchFiles :: Maybe OutputSink -> SearchPattern -> Maybe RemotePath -> Int
                   -> IO (Either UntrustedErr Text)

  , uioShellExecEnv :: Maybe OutputSink -> [(String, String)] -> ShellCommand -> Maybe RemotePath
                   -> IO (Either UntrustedErr Text)

  , uioShellExecGitEnv :: Maybe OutputSink -> [(String, String)] -> Maybe BS.ByteString
                   -> ShellCommand -> Maybe RemotePath
                   -> IO (Either UntrustedErr Text)

  , uioBinExecEnv :: Maybe OutputSink -> [(String, String)] -> CaptureSpec -> BinName -> [BinArg]
                 -> Maybe RemotePath
                 -> IO (Either UntrustedErr ExecOutput)

  , uioBinExecGitEnv :: Maybe OutputSink -> [(String, String)] -> Maybe BS.ByteString
                   -> CaptureSpec -> BinName -> [BinArg] -> Maybe RemotePath
                   -> IO (Either UntrustedErr ExecOutput)

  , uioWriteUpload :: UploadName -> BS.ByteString
                   -> IO (Either UntrustedErr Text)
    -- ^ Store a file a person attached to a message as
    -- @uploads/<name>@ in the workspace and return that relative path. The
    -- @uploads@ folder is created when missing and must not be a symlink;
    -- the file is created exclusively, so an existing file is never
    -- overwritten and a symlink is never followed. Content above
    -- 'attachmentBytesCeiling' is refused with 'UeBounded'.

  , uioReadUpload :: UploadName -> Int -> IO (Either UntrustedErr BS.ByteString)
  }

data WriteMode = WMWrite | WMAppend
  deriving stock (Eq, Show)

data UntrustedErr
  = UePath PathError
  | UeBounded Int
  | UeExec ExecError
  | UeIo Text
  deriving stock (Eq, Show)

renderUntrustedErr :: UntrustedErr -> Text
renderUntrustedErr = \case
  UePath pe   -> "path error: " <> T.pack (show pe)
  UeBounded n -> "content exceeds operator ceiling (" <> T.pack (show n) <> " bytes)"
  UeExec ee   -> renderExecError ee
  UeIo msg    -> "io error: " <> msg

renderExecError :: ExecError -> Text
renderExecError = \case
  ExecNotAllowed -> "operation not allowed by the operator policy"
  ExecLocalNotPermittedForUntrusted -> "local execution not permitted for untrusted opcodes in this configuration"
  ExecRemoteRequired -> "remote execution is required but no remote SSH backend is configured"
  ExecRemoteUnreachable -> "SSH connection to the remote execution host failed (unreachable or authentication failed)"
  ExecAuthFailed why -> "the remote host refused our credentials: " <> why
  ExecHostKeyMismatch -> "REMOTE HOST KEY MISMATCH — the remote host's key has changed. This is a hard security failure; never bypassed."
  ExecHostKeyUnknown -> "the remote host's key is not in known_hosts. Add it manually or use host-key adoption."
  ExecNotImplemented -> "the execution backend is not available (not implemented)"
  ExecNotImplementedReason reason -> "the execution backend is not available: " <> reason

mkLocalUntrustedIO :: WorkspaceRoot -> UntrustedIO
mkLocalUntrustedIO wsRoot =
  -- The workdir root itself, resolved once as the SafePath for @.@. This
  -- is the single source of truth for the \"untrusted opcodes share one
  -- workspace root\" invariant: 'uioShellExec' / 'uioBinExec' default to
  -- it when the caller omits a cwd, so every opcode agrees on the same
  -- root without any opcode needing to remember to pass it.
  let wsRootPath = case mkSafePathRemote wsRoot "." of
        Right sp -> getSafePath sp
        Left _   -> "/nonexistent-workdir-fail-closed"
  in UntrustedIO
  { uioReadFile = \rp scanBytes -> do
      let rel = T.unpack (getRemotePath rp)
      eSafe <- mkSafePathAllowAbs wsRoot rel
      case eSafe of
        Left pe  -> pure (Left (UePath pe))
        Right sp -> do
          eContent <- try (readBoundedLocal (getSafePath sp) scanBytes)
                        :: IO (Either IOException (BS.ByteString, Bool))
          pure $ case eContent of
            Left ioErr   -> Left (UeIo (T.pack (show ioErr)))
            Right (bs, truncated) ->
              let txt = TE.decodeUtf8Lenient bs
                  rawLines = T.lines txt
                  endsWithNl = not (BS.null bs) && BS.last bs == 0x0A
                  ls = if truncated && not endsWithNl
                         then init rawLines
                         else rawLines
                  n = length ls
              in Right LineWindow
                   { lwLines     = ls
                   , lwStart     = 0
                   , lwEnd       = n
                   , lwTotal     = n
                   , lwHasMore   = truncated
                   , lwTruncated = truncated
                   }
  , uioWriteFile = \rp content mode ceiling' -> do
      let rel       = T.unpack (getRemotePath rp)
          byteCount = BS.length (TE.encodeUtf8 content)
      if byteCount > ceiling'
        then pure (Left (UeBounded ceiling'))
        else do
          eSafe <- mkSafePathForWriteAllowAbs wsRoot rel
          case eSafe of
            Left pe  -> pure (Left (UePath pe))
            Right sp -> do
              eUnit <- try (writeLocal sp content mode) :: IO (Either IOException ())
              pure $ case eUnit of
                Left ioErr -> Left (UeIo (T.pack (show ioErr)))
                Right _    -> Right byteCount
  , uioPatchFile = \rp patch -> do
      let rel = T.unpack (getRemotePath rp)
      eSafe <- mkSafePathAllowAbs wsRoot rel
      case eSafe of
        Left pe  -> pure (Left (UePath pe))
        Right sp -> patchLocal sp patch
  , uioShellExec = \mSink cmd mCwd ->
      let argv = ["/bin/sh", "-c", T.unpack (textShellCommand cmd)]
      in case mCwd of
           Nothing -> runLocalFixedArgv mSink wsRoot False argv (Just wsRootPath)
           Just rp -> case mkSafePathRemote wsRoot (T.unpack (getRemotePath rp)) of
             Left pe  -> pure (Left (UePath pe))
             Right sp -> runLocalFixedArgv mSink wsRoot False argv (Just (getSafePath sp))
  , uioBinExec = \mSink cs bin bargs mCwd ->
      let argv = T.unpack (textBinName bin) : map (T.unpack . textBinArg) bargs
      in case resolveBinCwd wsRoot mCwd of
           Left pe       -> pure (Left (UePath pe))
           Right cwdAbs -> runLocalFixedArgvEnv mSink wsRoot True cs argv (Just cwdAbs) []
  , uioProcessList = \mSink ->
      case mkShellCommand "ps -o pid=,cmd=" of
        Left _   -> pure (Left (UeExec ExecNotImplemented))
        Right sh -> uioShellExec (mkLocalUntrustedIO wsRoot) mSink sh Nothing
  , uioProcessKill = \mSink pid ->
      case mkShellCommand ("kill " <> T.pack (show pid)) of
        Left _   -> pure (Left (UeExec ExecNotImplemented))
        Right sh -> do
          res <- uioShellExec (mkLocalUntrustedIO wsRoot) mSink sh Nothing
          pure (const (Right ()) =<< res)
  , uioSearchFiles = \mSink pat mPath _limit -> do
      let mRel = maybe "" (T.unpack . getRemotePath) mPath
      case mkSafePathRemote wsRoot mRel of
        Left pe  -> pure (Left (UePath pe))
        Right sp -> case mkShellCommand (buildRgCmd pat (Just sp)) of
          Left _   -> pure (Left (UeExec ExecNotImplemented))
          Right sh -> uioShellExec (mkLocalUntrustedIO wsRoot) mSink sh Nothing
  , uioShellExecEnv = \mSink extras cmd mCwd ->
      let argv = ["/bin/sh", "-c", T.unpack (textShellCommand cmd)]
      in case mCwd of
           Nothing -> fmap (fmap eoInline) (runLocalFixedArgvEnv mSink wsRoot False noCapture argv (Just wsRootPath) extras)
           Just rp -> case mkSafePathRemote wsRoot (T.unpack (getRemotePath rp)) of
             Left pe  -> pure (Left (UePath pe))
             Right sp -> fmap (fmap eoInline) (runLocalFixedArgvEnv mSink wsRoot False noCapture argv (Just (getSafePath sp)) extras)
  , uioShellExecGitEnv = \mSink extras _knownHosts cmd mCwd ->
      uioShellExecEnv (mkLocalUntrustedIO wsRoot) mSink extras cmd mCwd
  , uioBinExecEnv = \mSink extras cs bin bargs mCwd ->
      let argv = T.unpack (textBinName bin) : map (T.unpack . textBinArg) bargs
      in case resolveBinCwd wsRoot mCwd of
           Left pe       -> pure (Left (UePath pe))
           Right cwdAbs -> runLocalFixedArgvEnv mSink wsRoot True cs argv (Just cwdAbs) extras
  , uioBinExecGitEnv = \mSink extras _mKnownHosts cs bin bargs mCwd ->
      uioBinExecEnv (mkLocalUntrustedIO wsRoot) mSink extras cs bin bargs mCwd
  , uioWriteUpload = writeUploadLocal wsRoot
  , uioReadUpload = readUploadLocal wsRoot
  }

buildRgCmd :: SearchPattern -> Maybe SafePath -> Text
buildRgCmd pat mSafePath =
  T.pack ("rg -n -- " <> shellQuote (T.unpack (textSearchPattern pat))
          <> " " <> shellQuote (maybe "." getSafePath mSafePath))

readBoundedLocal :: FilePath -> Int -> IO (BS.ByteString, Bool)
readBoundedLocal path maxBytes = do
  bs <- BS.readFile path
  let len = BS.length bs
  if len <= maxBytes
    then pure (bs, False)
    else pure (BS.take maxBytes bs, True)

writeLocal :: SafePath -> Text -> WriteMode -> IO ()
writeLocal sp content mode =
  let path  = getSafePath sp
      bytes = TE.encodeUtf8 content
  in case mode of
       WMAppend -> BS.appendFile path bytes
       WMWrite  -> do
         let tmp = path <> ".seal-write-tmp"
         BS.writeFile tmp bytes
         renameFile tmp path

writeUploadLocal :: WorkspaceRoot -> UploadName -> BS.ByteString -> IO (Either UntrustedErr Text)
writeUploadLocal wsRoot@(WorkspaceRoot root) name bytes
  | BS.length bytes > attachmentBytesCeiling = pure (Left (UeBounded attachmentBytesCeiling))
  | otherwise = do
      eDir <- try prepareDir :: IO (Either IOException (Maybe FilePath))
      case eDir of
        Left ioErr -> pure (Left (UeIo (T.pack (show ioErr))))
        Right (Just bad) -> pure (Left (UePath (PathEscapesWorkspace bad)))
        Right Nothing -> do
          eSafe <- mkSafePathForWrite wsRoot (T.unpack rel)
          case eSafe of
            Left pe -> pure (Left (UePath pe))
            Right sp -> do
              let flags = defaultFileFlags { exclusive = True, nofollow = True, creat = Just 0o600 }
              eWrite <- try (do
                fd <- openFd (getSafePath sp) WriteOnly flags
                h <- fdToHandle fd
                BS.hPut h bytes
                hClose h) :: IO (Either IOException ())
              pure $ case eWrite of
                Left ioErr
                  | isAlreadyExistsError ioErr -> Left (UeIo "an upload with this name already exists")
                  | otherwise -> Left (UeIo (T.pack (show ioErr)))
                Right () -> Right rel
  where
    rel = uploadRelPath name
    prepareDir = do
      canonRoot <- canonicalizePath root
      let dir = canonRoot </> T.unpack uploadsDir
      createDirectoryIfMissing False dir
      st <- getSymbolicLinkStatus dir
      pure (if isDirectory st then Nothing else Just dir)

readUploadLocal :: WorkspaceRoot -> UploadName -> Int -> IO (Either UntrustedErr BS.ByteString)
readUploadLocal wsRoot name limit = do
  eSafe <- mkSafePath wsRoot (T.unpack (uploadRelPath name))
  case eSafe of
    Left pe -> pure (Left (UePath pe))
    Right sp -> do
      eRead <- try (do
        fd <- openFd (getSafePath sp) ReadOnly defaultFileFlags { nofollow = True }
        h <- fdToHandle fd
        size <- hFileSize h
        r <- if size > fromIntegral limit
          then pure Nothing
          else Just <$> BS.hGet h (fromIntegral size)
        hClose h
        pure r) :: IO (Either IOException (Maybe BS.ByteString))
      pure $ case eRead of
        Left ioErr -> Left (UeIo (T.pack (show ioErr)))
        Right Nothing -> Left (UeBounded limit)
        Right (Just bs) -> Right bs

uploadStoredMarker :: Text
uploadStoredMarker = "seal-upload-stored"

writeUploadRemote :: SshConfig -> RemoteRunner -> UploadName -> BS.ByteString -> IO (Either UntrustedErr Text)
writeUploadRemote sshCfg runner name bytes
  | BS.length bytes > attachmentBytesCeiling = pure (Left (UeBounded attachmentBytesCeiling))
  | otherwise =
      case ( mkSafePathRemote (wsRootFromCfg sshCfg) (T.unpack uploadsDir)
           , mkSafePathRemote (wsRootFromCfg sshCfg) (T.unpack (uploadRelPath name)) ) of
        (Left pe, _) -> pure (Left (UePath pe))
        (_, Left pe) -> pure (Left (UePath pe))
        (Right dirSp, Right fileSp) -> do
          let dir = shellQuote (getSafePath dirSp)
              file = shellQuote (getSafePath fileSp)
              cmd = T.pack ("set -C && mkdir -p " <> dir
                            <> " && test -d " <> dir <> " && test ! -L " <> dir
                            <> " && cat > " <> file
                            <> " && printf '%s' " <> T.unpack uploadStoredMarker)
          res <- runRemoteStdin runner Nothing (sshExecArgv sshCfg cmd) bytes
          pure $ case res of
            Left e -> Left (UeExec e)
            Right out
              | T.strip out == uploadStoredMarker -> Right (uploadRelPath name)
              | otherwise -> Left (UeIo ("could not store " <> uploadNameText name <> " on the execution machine"))

readUploadRemote :: SshConfig -> RemoteRunner -> UploadName -> Int -> IO (Either UntrustedErr BS.ByteString)
readUploadRemote sshCfg runner name limit =
  case mkSafePathRemote (wsRootFromCfg sshCfg) (T.unpack (uploadRelPath name)) of
    Left pe -> pure (Left (UePath pe))
    Right sp -> do
      let cmd = T.pack ("head -c " <> show (limit + 1) <> " -- " <> shellQuote (getSafePath sp))
      res <- runRemoteStream runner (sshExecArgv sshCfg cmd) (\h -> BS.hGet h (limit + 1))
      pure $ case res of
        Left e -> Left (UeExec e)
        Right bs
          | BS.length bs > limit -> Left (UeBounded limit)
          | otherwise -> Right bs

patchArgv :: FilePath -> [String]
patchArgv target =
  [ "patch", "--batch", "--fuzz=0", "--ignore-whitespace"
  , "-p0", "--no-backup-if-mismatch", "-r", "-", "--", target
  ]

singleFilePatch :: Text -> Either Text ()
singleFilePatch patch
  | T.null (T.strip patch) = Left "the patch is empty"
  | headers > 1 =
      Left ("the patch touches " <> T.pack (show headers)
            <> " files; FILE_PATCH applies one file at a time. Split it into "
            <> "one patch per file (each needs its own FILE_PATCH call).")
  | otherwise = Right ()
  where
    headers = length [ () | l <- T.lines patch, "--- " `T.isPrefixOf` l ]

patchLocal :: SafePath -> Text -> IO (Either UntrustedErr ())
patchLocal sp patch =
  case singleFilePatch patch of
    Left err -> pure (Left (UeIo err))
    Right () -> do
      res <- runLocalStdin Nothing (patchArgv (getSafePath sp)) (TE.encodeUtf8 patch)
      pure $ case res of
        Left err                  -> Left err
        Right (ExitSuccess, _, _) -> Right ()
        Right (ExitFailure n, out, err) ->
          Left (UeIo (patchFailure (T.pack (show n)) out err))

patchFailure :: Text -> Text -> Text -> Text
patchFailure code out err
  | not (T.null (T.strip err)) = T.strip err
  | not (T.null (T.strip out)) = T.strip out
  | otherwise = "patch failed with exit code " <> code

patchExitAnnotation :: Text -> Maybe Text
patchExitAnnotation out = case status of
    Nothing  -> Nothing
    Just "0" -> Nothing
    Just n   -> Just (patchFailure n body errText)
  where
    marker = "\n[exit code: "
    (body, rest) = T.breakOn marker out
    status
      | T.null rest = Nothing
      | otherwise   =
          Just (T.takeWhile (/= ']') (T.drop (T.length marker) rest))
    errText = rest

runLocalFixedArgv
  :: Maybe OutputSink -> WorkspaceRoot -> Bool -> [String] -> Maybe String
  -> IO (Either UntrustedErr Text)
runLocalFixedArgv mSink wsRoot treat127AsMissing argv mCwd =
  fmap (fmap eoInline)
       (runLocalFixedArgvEnv mSink wsRoot treat127AsMissing noCapture argv mCwd [])

runLocalStdin
  :: Maybe OutputSink -> [String] -> ByteString
  -> IO (Either UntrustedErr (ExitCode, Text, Text))
runLocalStdin mSink argv stdinBytes = do
  let (program, args) = case argv of
        (p : as) -> (p, as)
        []       -> error "runLocalStdin: empty argv (unreachable)"
  logExecDebug "[local stdin]" argv Nothing []
  inherited <- getEnvironment
  let cp = (proc program args)
             { std_in = CreatePipe, std_out = CreatePipe, std_err = CreatePipe
             , env = Just inherited
             , create_group = True
             }
  res <- try @IOException
         (withManagedProcess cp $ \ph mIn hOut hErr -> do
            case mIn of
              Nothing  -> pure ()
              Just hIn -> BS.hPut hIn stdinBytes >> hClose hIn
            (out, _) <- readToSink mSink hOut 50_000
            (err, _) <- readToSink mSink hErr 50_000
            ec  <- waitForProcess ph
            pure (ec, out, err))
  pure $ case res of
    Left ioErr -> Left (UeIo (T.pack (show ioErr)))
    Right t    -> Right t

-- | Run a fixed-argv program locally with env overrides. The @extras@
-- are MERGED over the inherited environment ('getEnvironment'): the
-- process inherits the harness env (PATH, HOME, etc.) plus the overrides
-- (e.g. @SSH_AUTH_SOCK@, @GIT_SSH_COMMAND@, @GIT_TERMINAL_PROMPT=0@). This
-- is the local-arm env-override seam (W2) — the secret-free auth env for
-- deploy-key ops. The overrides are NEVER secret bytes (only paths +
-- non-secret values); the secret lives only in the forwarded agent's
-- memory.
runLocalFixedArgvEnv
  :: Maybe OutputSink -> WorkspaceRoot -> Bool -> CaptureSpec -> [String] -> Maybe String
  -> [(String, String)]
  -> IO (Either UntrustedErr ExecOutput)
runLocalFixedArgvEnv mSink wsRoot treat127AsMissing cs argv mCwd extras
  | csCapture cs == CaptureNone && isNothing (csStdin cs) = plain
  | otherwise = capturing
  where
    (program, args) = case argv of
      (p : as) -> (p, as)
      []       -> error "runLocalFixedArgvEnv: empty argv (unreachable)"

    plain = do
      logExecDebug "[local]" argv mCwd extras
      inherited <- getEnvironment
      let env' = Just (mergeEnv inherited extras)
          cp = (proc program args)
                  { std_in = NoStream, std_out = CreatePipe, std_err = CreatePipe
                  , cwd = mCwd, env = env', create_group = True }
      res <- try @IOException
             (withManagedProcess cp $ \ph _mIn mOut mErr -> do
                (out, _) <- readToSink mSink mOut 50_000
                (err, _) <- readToSink mSink mErr 50_000
                ec  <- waitForProcess ph
                pure (ec, out, err))
      pure $ case res of
        Left _ioErr                     -> Left (UeExec ExecNotImplemented)
        Right (ExitSuccess, out, _)     -> Right (ExecOutput out emptyCaptureResult 0)
        Right (ExitFailure 127, _, _)
          | treat127AsMissing           -> Left (UeExec ExecNotImplemented)
        Right (ExitFailure n, out, err) ->
          Right (ExecOutput (formatExitResult n out err) emptyCaptureResult n)

    capturing = do
      logExecDebug "[local]" argv mCwd extras
      inherited <- getEnvironment
      let env' = Just (mergeEnv inherited extras)
      eIn <- localStdin wsRoot (csStdin cs)
      case eIn of
        Left e -> pure (Left e)
        Right mInH -> do
          eFiles <- openCaptureFiles wsRoot cs
          case eFiles of
            Left e -> pure (Left e)
            Right files -> bracket (pure files) closeCaptureFiles $ \fs -> do
              (stdOutStream, stdErrStream) <- captureStreams cs fs
              res <- try @IOException
                     (withManagedProcess
                        ((proc program args)
                          { std_in  = maybe NoStream UseHandle mInH
                          , std_out = stdOutStream
                          , std_err = stdErrStream
                          , cwd = mCwd, env = env', create_group = True })
                        (\ph _mInH mOutH mErrH -> do
                           ec <- waitForProcess ph
                           (outTxt, mOutCr) <- readOne mSink wsRoot cs fs (cfOut fs) mOutH
                           (errTxt, mErrCr) <-
                             if cfCombined fs
                               then pure ("", mOutCr)
                               else readOne mSink wsRoot cs fs (cfErr fs) mErrH
                           pure (ec, outTxt, mOutCr, errTxt, mErrCr)))
              pure $ case res of
                Left _ioErr -> Left (UeExec ExecNotImplemented)
                Right (ExitFailure 127, _, _, _, _)
                  | treat127AsMissing -> Left (UeExec ExecNotImplemented)
                Right (ec, outTxt, mOutCr, errTxt, mErrCr) ->
                  let code = case ec of ExitSuccess -> 0; ExitFailure n -> n
                      cr = CaptureResult (csCapture cs) mOutCr mErrCr
                  in Right (ExecOutput (renderCapture cr outTxt errTxt code) cr code)

data CaptureFiles = CaptureFiles
  { cfOut :: Maybe (Handle, FilePath)
  , cfErr :: Maybe (Handle, FilePath)
  , cfCombined :: Bool
  , cfPipe :: Maybe (IORef Handle)
  }

capturesOut, capturesErr :: CaptureSpec -> Bool
capturesOut cs = csCapture cs `elem` [CaptureStdout, CaptureBoth, CaptureBothCombined]
capturesErr cs = csCapture cs `elem` [CaptureStderr, CaptureBoth, CaptureBothCombined]

openCaptureFiles :: WorkspaceRoot -> CaptureSpec -> IO (Either UntrustedErr CaptureFiles)
openCaptureFiles wsRoot cs
  | not (capturesOut cs) && not (capturesErr cs) =
      pure (Right (CaptureFiles Nothing Nothing False Nothing))
  | otherwise = do
      eTmp <- ensureTmpDir wsRoot
      case eTmp of
        Left e -> pure (Left e)
        Right tmpDir -> do
          tok <- resolveToken cs
          let combined = csCapture cs == CaptureBothCombined
              outRole = if combined then RoleCombined else RoleOut
              mOutName = if capturesOut cs || combined
                           then Just (captureBaseName outRole tok) else Nothing
              mErrName = if capturesErr cs && not combined
                           then Just (captureBaseName RoleErr tok) else Nothing
          eOut <- openMaybe tmpDir mOutName
          case eOut of
            Left e -> pure (Left e)
            Right mOut -> do
              eErr <- openMaybe tmpDir mErrName
              case eErr of
                Left e -> do
                  case mOut of
                    Nothing      -> pure ()
                    Just (h, fp) -> hClose h >> removeIfExists fp
                  pure (Left e)
                Right mErr -> do
                  pipeRef <- if combined
                               then Just <$> newIORef (error "unset")
                               else pure Nothing
                  pure (Right (CaptureFiles mOut mErr combined pipeRef))
  where
    openMaybe _ Nothing = pure (Right Nothing)
    openMaybe dir (Just n) = fmap Just <$> openCaptureFile dir n

readOne
  :: Maybe OutputSink -> WorkspaceRoot -> CaptureSpec -> CaptureFiles
  -> Maybe (Handle, FilePath) -> Maybe Handle
  -> IO (Text, Maybe (Text, Integer))
readOne mSink wsRoot cs fs mTarget mH
  | cfCombined fs, Just (hTarget, path) <- mTarget = do
      mPipe <- traverse readIORef (cfPipe fs)
      n <- maybe (pure 0) (\hIn -> streamToFile mSink hIn hTarget) mPipe
      hClose hTarget
      pure ("", Just (relativizeCapturePath (wsRootPath' wsRoot) path, n))
  | capturesStream cs mTarget, Just (hTarget, path) <- mTarget = do
      hClose hTarget
      n <- getFileSize path
      pure ("", Just (relativizeCapturePath (wsRootPath' wsRoot) path, n))
  | otherwise = do
      (txt, _) <- readToSink mSink mH 50_000
      pure (txt, Nothing)

capturesStream :: CaptureSpec -> Maybe (Handle, FilePath) -> Bool
capturesStream _ (Just _) = True
capturesStream _ Nothing  = False

wsRootPath' :: WorkspaceRoot -> FilePath
wsRootPath' (WorkspaceRoot r) = r

ensureTmpDir :: WorkspaceRoot -> IO (Either UntrustedErr FilePath)
ensureTmpDir (WorkspaceRoot root) = do
  e <- try @IOException $ do
    canonRoot <- canonicalizePath root
    let dir = canonRoot </> "tmp"
    createDirectoryIfMissing True dir
    st <- getSymbolicLinkStatus dir
    pure (dir, isDirectory st)
  pure $ case e of
    Left ioErr -> Left (UeIo (T.pack (show ioErr)))
    Right (dir, True)  -> Right dir
    Right (dir, False) -> Left (UePath (PathEscapesWorkspace dir))

openCaptureFile :: FilePath -> Text -> IO (Either UntrustedErr (Handle, FilePath))
openCaptureFile tmpDir name = do
  let path = tmpDir </> T.unpack name
      flags = defaultFileFlags { exclusive = True, nofollow = True, creat = Just 0o600 }
  e <- try @IOException $ do
    fd <- openFd path WriteOnly flags
    h <- fdToHandle fd
    pure (h, path)
  pure $ case e of
    Left ioErr
      | isAlreadyExistsError ioErr ->
          Left (UeIo ("could not create the capture file in tmp/ (name collision); "
                      <> "nothing was overwritten"))
      | otherwise -> Left (UeIo (T.pack (show ioErr)))
    Right ok -> Right ok

removeIfExists :: FilePath -> IO ()
removeIfExists p = void (removeFile p `catch` \(_ :: IOException) -> pure ())

closeCaptureFiles :: CaptureFiles -> IO ()
closeCaptureFiles fs = do
  let close (h, _) = hClose h `catch` \(_ :: IOException) -> pure ()
  maybe (pure ()) close (cfOut fs)
  maybe (pure ()) close (cfErr fs)

captureStreams :: CaptureSpec -> CaptureFiles -> IO (StdStream, StdStream)
captureStreams cs fs
  | cfCombined fs, Just _ <- cfOut fs = do
      (r, w) <- createPipe
      hRead <- fdToHandle r
      hWrite <- fdToHandle w
      hWrite2 <- hDuplicate hWrite
      maybe (pure ()) (`writeIORef` hRead) (cfPipe fs)
      pure (UseHandle hWrite, UseHandle hWrite2)
  | otherwise = do
      outS <- if capturesOut cs then streamTo (cfOut fs) else pure CreatePipe
      errS <- if capturesErr cs then streamTo (cfErr fs) else pure CreatePipe
      pure (outS, errS)

streamTo :: Maybe (Handle, FilePath) -> IO StdStream
streamTo Nothing = pure CreatePipe
streamTo (Just (h, _)) = UseHandle <$> hDuplicate h

streamToFile :: Maybe OutputSink -> Handle -> Handle -> IO Integer
streamToFile mSink hIn hOut = go 0
  where
    go !n = do
      chunk <- BS.hGetSome hIn 32768
      if BS.null chunk
        then pure n
        else do
          BS.hPut hOut chunk
          maybe (pure ()) (`sinkWrite` chunk) mSink
          go (n + fromIntegral (BS.length chunk))

localStdin :: WorkspaceRoot -> Maybe Text -> IO (Either UntrustedErr (Maybe Handle))
localStdin _ Nothing = pure (Right Nothing)
localStdin wsRoot (Just p) = do
  eSafe <- try @IOException (mkSafePathAllowAbs wsRoot (T.unpack p))
  case eSafe of
    Left ioErr -> pure (Left (UeIo (T.pack (show ioErr))))
    Right (Left pe) -> pure (Left (UePath pe))
    Right (Right sp) -> do
      e <- try @IOException $ do
        st <- getFileStatus (getSafePath sp)
        if isRegularFile st
          then Just <$> openBinaryFile (getSafePath sp) ReadMode
          else pure Nothing
      pure $ case e of
        Left ioErr -> Left (UeIo (T.pack (show ioErr)))
        Right Nothing -> Left (UePath (PathDoesNotExist (T.unpack p)))
        Right (Just h) -> Right (Just h)

absoluteStdin :: Text -> Text -> Text
absoluteStdin root p
  | "/" `T.isPrefixOf` p = p
  | otherwise            = root <> "/" <> p

wantsRemoteCapture :: CaptureSpec -> Bool
wantsRemoteCapture cs = csCapture cs /= CaptureNone || isJust (csStdin cs)

credentialPayload :: [(String, String)] -> Maybe BS.ByteString
credentialPayload extras
  | hasSecretExtras extras =
      Just (BS.intercalate (BS.singleton 10)
              (map (TE.encodeUtf8 . T.pack . snd) extras) <> BS.singleton 10)
  | otherwise = Nothing

data RemoteCaptureNames = RemoteCaptureNames
  { rcnOut :: Maybe Text
  , rcnErr :: Maybe Text
  , rcnShared :: Bool
  }

remoteCaptureNames :: CaptureSpec -> Text -> RemoteCaptureNames
remoteCaptureNames cs tok = case csCapture cs of
  CaptureNone         -> RemoteCaptureNames Nothing Nothing False
  CaptureStdout       -> RemoteCaptureNames (Just (captureBaseName RoleOut tok)) Nothing False
  CaptureStderr       -> RemoteCaptureNames Nothing (Just (captureBaseName RoleErr tok)) False
  CaptureBoth         -> RemoteCaptureNames (Just (captureBaseName RoleOut tok))
                                            (Just (captureBaseName RoleErr tok)) False
  CaptureBothCombined -> RemoteCaptureNames (Just (captureBaseName RoleCombined tok)) Nothing True

stdinGuardSh :: Text -> Text
stdinGuardSh p =
  let qp = T.pack (shellQuote (T.unpack p))
  in T.concat
       [ "{ d=$(cd -- $(dirname -- ", qp, ") && pwd -P) || exit 1; "
       , "case $d in \"$R\"|\"$R\"/*) ;; *) exit 1 ;; esac; "
       , "[ ! -L $d/$(basename -- ", qp, ") ] || exit 1; "
       , "[ -f $d/$(basename -- ", qp, ") ] || exit 1; }"
       ]

remoteCaptureSh
  :: Text
  -> Text
  -> [String]
  -> RemoteCaptureNames
  -> Maybe Text
  -> Bool
  -> Text
remoteCaptureSh root cwd argv names mStdin readCredential =
  T.concat
    [ "mkdir -p ", q(root <> "/tmp")
    , " && R=$(cd -- ", q root, " && pwd -P) || exit 1"
    , maybe "" (\p -> " && " <> stdinGuardSh (absoluteStdin root p)) mStdin
    , " && [ \"$(cd -- ", q(root <> "/tmp"), " && pwd -P)\" = \"$R/tmp\" ]"
    , " && cd -- \"$R/tmp\" && umask 077 && set -C"
    , if readCredential then " && { read -r K; export K; }" else ""
    , " && ", collisionGuard
    , " && { ( cd -- ", q cwd, " && exec ", T.unwords (map T.pack argv)
    , stdinRedirect, " )", redirect, "; rc=$?; }"
    , " && { ", counts
    , "printf 'seal-capture status=ok code=%s out=%s err=%s\\n' \"$rc\" \"$o\" \"$e\"; }"
    ]
  where
    q t = T.pack (shellQuote (T.unpack t))
    -- @read -r@ must consume the credential payload; @< <file>@ binds to the
    -- exec'd command, so the two do not compete for stdin.
    -- Deterministic stdin: a real file when asked for, otherwise /dev/null.
    -- The credential read happens OUTSIDE the subshell, so closing the
    -- command's stdin does not starve it (design §5.6).
    stdinRedirect = case mStdin of
      Nothing -> " </dev/null"
      Just p  -> " < " <> q (absoluteStdin root p)
    redirect = case (rcnShared names, rcnOut names, rcnErr names) of
      (True, Just o, _)   -> " > " <> q o <> " 2>&1"
      (_, Just o, Just e) -> " > " <> q o <> " 2> " <> q e
      (_, Just o, Nothing) -> " > " <> q o
      (_, Nothing, Just e) -> " 2> " <> q e
      (_, Nothing, Nothing) -> ""
    collisionGuard =
      case catMaybes [rcnOut names, rcnErr names] of
        [] -> "true"
        ns -> "{ "
              <> T.intercalate "; " [ "if [ -e " <> q n
                                       <> " ]; then printf 'seal-capture status=collision\\n'; exit 0; fi"
                                    | n <- ns ]
              <> "; }"
    counts = case (rcnOut names, rcnErr names) of
      (Just o, Just e)   -> "o=$(wc -c < " <> q o <> "); e=$(wc -c < " <> q e <> "); "
      (Just o, Nothing)  -> "o=$(wc -c < " <> q o <> "); e=-1; "
      (Nothing, Just e)  -> "o=-1; e=$(wc -c < " <> q e <> "); "
      (Nothing, Nothing) -> "o=-1; e=-1; "

data RemoteStatus
  = RemoteCaptureDone !Int !(Maybe Integer) !(Maybe Integer)
  | RemoteCaptureCollision

parseRemoteStatus :: Text -> Maybe RemoteStatus
parseRemoteStatus txt =
  case [ l | l <- reverse (T.lines txt), statusPrefix `T.isPrefixOf` l ] of
    (l : _) -> parseLine l
    []      -> Nothing
  where
    statusPrefix = "seal-capture "
    parseLine l
      | l == "seal-capture status=collision" = Just RemoteCaptureCollision
      | Just rest <- T.stripPrefix "seal-capture status=ok " l =
          case T.words rest of
            [kw, ow, ew] -> do
              codeS <- T.stripPrefix "code=" kw
              outS  <- T.stripPrefix "out=" ow
              errS  <- T.stripPrefix "err=" ew
              code  <- readInt codeS
              pure (RemoteCaptureDone code (count outS) (count errS))
            _ -> Nothing
      | otherwise = Nothing
    readInt s = case reads (T.unpack s) of
      [(n, "")] -> Just n
      _         -> Nothing
    count s
      | s == "-1" = Nothing
      | otherwise = case reads (T.unpack s) of
          [(n, "")] -> Just n
          _         -> Nothing

runRemoteCapture
  :: Maybe OutputSink
  -> RemoteRunner
  -> SshConfig
  -> CaptureSpec
  -> FilePath
  -> [String]
  -> [(String, String)]
  -> Maybe BS.ByteString
  -> IO (Either UntrustedErr ExecOutput)
runRemoteCapture mSink runner cfg cs cwd argv extras mPayload = do
  tok <- resolveToken cs
  let root = getRemotePath (scWorkspace cfg)
      names = remoteCaptureNames cs tok
      readCredential = isJust mPayload
      payload = remoteCaptureSh root (T.pack cwd) (map shellQuote argv) names
                                 (csStdin cs) readCredential
      fullCmd | readCredential, Just _ <- mPayload =
                  let keys = map fst extras
                      readCmds = T.intercalate "; " (map (\k -> T.pack ("read -r " <> k)) keys)
                      exportList = T.unwords (map T.pack keys)
                      escaped = T.replace "'" "'\\''" payload
                  in "sh -c '" <> readCmds <> "; export " <> exportList <> "; " <> escaped <> "'"
              | otherwise = payload
  case shellCmd fullCmd of
    Left e -> pure (Left e)
    Right cmd -> do
      let sshArgv = sshExecArgv cfg (textShellCommand cmd)
      logExecDebug "[remote ssh]" sshArgv Nothing
        (if null extras then [] else redactEnv extras)
      res <- case mPayload of
        Just bs | readCredential -> runRemoteStdin runner mSink sshArgv bs
        _ -> runRemote runner mSink sshArgv
      pure $ case res of
        Left e -> Left (UeExec e)
        Right out -> case parseRemoteStatus out of
          Just RemoteCaptureCollision ->
            Left (UeExec (ExecNotImplementedReason
              "could not create the capture file in tmp/ (name collision); nothing was overwritten"))
          Just (RemoteCaptureDone code mOut mErr) ->
            let outRole = if csCapture cs == CaptureBothCombined
                            then RoleCombined else RoleOut
                cr = CaptureResult (csCapture cs)
                       (fmap (capturedPath (captureBaseName outRole tok)) mOut)
                       (fmap (capturedPath (captureBaseName RoleErr tok)) mErr)
                blob = inlineFromStatus out
                (inlineOut, inlineErr) = case (mOut, mErr) of
                  (Just _, Nothing) -> ("", blob)
                  (Nothing, Just _) -> (blob, "")
                  _                 -> (blob, blob)
            in Right (ExecOutput (renderCapture cr inlineOut inlineErr code) cr code)
          Nothing ->
            Left (UeExec (ExecNotImplementedReason
              "the remote capture did not report a status line"))

capturedPath :: Text -> Integer -> (Text, Integer)
capturedPath base n = ("tmp/" <> base, n)

inlineFromStatus :: Text -> Text
inlineFromStatus txt =
  case reverse (T.lines txt) of
    (l : rest)
      | "seal-capture " `T.isPrefixOf` l -> T.intercalate "\n" (reverse rest)
    _ -> txt

remotePlain
  :: CaptureSpec -> IO (Either UntrustedErr Text)
  -> IO (Either UntrustedErr ExecOutput)
remotePlain cs act
  | csCapture cs == CaptureNone && isNothing (csStdin cs) =
      fmap (fmap (\t -> ExecOutput t emptyCaptureResult 0)) act
  | otherwise =
      pure (Left (UeExec (ExecNotImplementedReason
        "remote output capture was requested on an exec path that does not implement it")))

-- | Merge env overrides over the inherited environment. The @overrides@
-- WIN on collision (per-op auth env must shadow any ambient value — e.g.
-- a user's ambient @SSH_AUTH_SOCK@ must NOT override the per-op agent's
-- socket, or git would sign with the user's ambient agent keys, breaking
-- the per-op scoping invariant in design §4.6). The result is sorted by
-- key for a deterministic order (mainly for test assertions —
-- @CreateProcess.env@ is order-insensitive but a stable order makes the
-- recording-fake + no-disk tests' diffs readable).
--
-- Implementation: @Map.union left right@ keeps @left@ on collision; putting
-- @overrides@ as @left@ makes overrides win. Mirrors
-- 'Seal.Git.Repo.readProcessBinaryCwdEnv' (which uses
-- @Map.union (Map.fromList extras) (Map.fromList inherited)@ — same
-- extras-win semantics).
mergeEnv :: [(String, String)] -> [(String, String)] -> [(String, String)]
mergeEnv inherited overrides =
  Map.toList (Map.union (Map.fromList overrides) (Map.fromList inherited))

secretEnvKeys :: Set String
secretEnvKeys = Set.fromList
  [ "GH_TOKEN"
  , "GITHUB_TOKEN"
  , "GIT_CONFIG_PARAMETERS"
  , "http.extraHeader"
  -- The machine-key passphrase, exported for SSH_ASKPASS. It must never appear
  -- in a rendered command line: the helper reads it from the child's
  -- environment, and 'redactEnv' is what keeps it out of any log written from
  -- here.
  , "SEAL_ASKPASS_SECRET"
  ]

hasSecretExtras :: [(String, String)] -> Bool
hasSecretExtras = any (\(k, _) -> k `Set.member` secretEnvKeys)

redactEnv :: [(String, String)] -> [(String, String)]
redactEnv = map (\(k, v) ->
  if k `Set.member` secretEnvKeys then (k, "<redacted>") else (k, v))

logExecDebug :: String -> [String] -> Maybe String -> [(String, String)] -> IO ()
logExecDebug tag argv mCwd extras =
  globalLogIO DebugS (K.ls msg)
  where
    msg = T.pack (unwords (filter (not . null) parts))
    parts =
      [ tag ]
      <> envPart
      <> cwdPart
      <> [ unwords (map shellQuoteArgv argv) ]
    -- Secret values NEVER reach the log: 'redactEnv' replaces the values
    -- of 'secretEnvKeys' with <redacted> before rendering. Non-secret
    -- keys (SSH_AUTH_SOCK, GIT_TERMINAL_PROMPT, ...) pass through so
    -- operators can still diagnose credential-injection plumbing.
    envPart = case redactEnv extras of
      [] -> []
      xs -> [ unwords (map (\(k, v) -> k <> "=" <> v) xs) ]
    cwdPart = case mCwd of
      Just c  -> ["cd " <> c <> " &&"]
      Nothing -> []
    shellQuoteArgv s
      | any (\c -> c == ' ' || c == '\'' || c == '"' || c == '$' || c == '`') s = "'" <> s <> "'"
      | otherwise = s

mkRemoteUntrustedIO :: SshConfig -> RemoteRunner -> UntrustedIO
mkRemoteUntrustedIO = mkRemoteUntrustedIOFromRunner

mkRemoteUntrustedIOFromRunner :: SshConfig -> RemoteRunner -> UntrustedIO
mkRemoteUntrustedIOFromRunner sshCfg runner =
  -- The workdir root itself, resolved once as the SafePath for @.@. This
  -- is the single source of truth for the \"untrusted opcodes share one
  -- workspace root\" invariant on the remote arm: 'uioShellExec' /
  -- 'uioBinExec' default to it when the caller omits a cwd, so every
  -- opcode agrees on the same root (the remote @scWorkspace@), not the
  -- remote user's home or wherever the SSH server drops it.
  let wsRootPath = case mkSafePathRemote (wsRootFromCfg sshCfg) "." of
        Right sp -> getSafePath sp
        Left _   -> "/nonexistent-workdir-fail-closed"
  in UntrustedIO
  { uioReadFile = \rp scanBytes ->
      let rel = T.unpack (getRemotePath rp)
      in case mkSafePathRemoteAllowAbs (wsRootFromCfg sshCfg) rel of
           Left pe  -> pure (Left (UePath pe))
           Right sp -> do
             let absPath = getSafePath sp
                 cmd = T.pack ("head -c " <> show scanBytes <> " " <> shellQuote absPath)
             res <- runRemoteShellText Nothing runner sshCfg cmd
             pure (Right . lineWindowFromText =<< res)
  , uioWriteFile = \rp content mode _ceiling' -> do
      let rel       = T.unpack (getRemotePath rp)
          byteCount = BS.length (TE.encodeUtf8 content)
      case mkSafePathRemoteAllowAbs (wsRootFromCfg sshCfg) rel of
        Left pe  -> pure (Left (UePath pe))
        Right sp -> do
          let absPath  = getSafePath sp
              teeFlag = case mode of WMWrite -> "" ; WMAppend -> "-a "
              cmd  = T.pack ("tee " <> teeFlag <> shellQuote absPath)
              argv = sshExecArgv sshCfg cmd
          res <- runRemoteStdin runner Nothing argv (TE.encodeUtf8 content)
          pure (either (Left . UeExec) (const (Right byteCount)) res)
  , uioPatchFile = \rp patch -> do
      let rel = T.unpack (getRemotePath rp)
      case mkSafePathRemoteAllowAbs (wsRootFromCfg sshCfg) rel of
        Left pe  -> pure (Left (UePath pe))
        Right sp -> case singleFilePatch patch of
          Left err -> pure (Left (UeIo err))
          Right () -> do
            let argv = sshExecArgv sshCfg (T.pack (unwords (patchArgv (getSafePath sp))))
            res <- runRemoteStdin runner Nothing argv (TE.encodeUtf8 patch)
            pure $ case res of
              Left e -> Left (UeExec e)
              Right out -> case patchExitAnnotation out of
                Nothing  -> Right ()
                Just msg -> Left (UeIo msg)
  , uioShellExec = \mSink cmd mCwd ->
      let prefixCd p = "cd " <> shellQuote p <> " && "
      in case mCwd of
        Nothing -> runRemoteShellText mSink runner sshCfg
                     (T.pack (prefixCd wsRootPath
                              <> T.unpack (textShellCommand cmd)))
        Just rp ->
          case mkSafePathRemote (wsRootFromCfg sshCfg) (T.unpack (getRemotePath rp)) of
            Left pe  -> pure (Left (UePath pe))
            Right sp ->
              let cdCmd = "cd " <> shellQuote (getSafePath sp)
                          <> " && " <> T.unpack (textShellCommand cmd)
              in runRemoteShellText mSink runner sshCfg (T.pack cdCmd)
  , uioBinExec = \mSink cs bin bargs mCwd ->
      let argv' = T.unpack (textBinName bin) : map (T.unpack . textBinArg) bargs
      in case resolveBinCwd (wsRootFromCfg sshCfg) mCwd of
           Left pe  -> pure (Left (UePath pe))
           Right cwdPath ->
             if wantsRemoteCapture cs
               then runRemoteCapture mSink runner sshCfg cs cwdPath argv' [] Nothing
               else let cmd = T.pack ("cd " <> shellQuote cwdPath <> " && "
                                    <> T.unpack (T.intercalate " " (map (T.pack . shellQuote) argv')))
                    in remotePlain cs (runRemoteShellText mSink runner sshCfg cmd)
  , uioProcessList = \mSink ->
      runRemoteShellText mSink runner sshCfg "ps -o pid=,cmd="
   , uioProcessKill = \mSink pid -> do
       res <- runRemoteShellText mSink runner sshCfg ("kill " <> T.pack (show pid))
       pure (const (Right ()) =<< res)
   , uioSearchFiles = \mSink pat mPath _limit ->
       let mRel = maybe "" (T.unpack . getRemotePath) mPath
       in case mkSafePathRemote (wsRootFromCfg sshCfg) mRel of
            Left pe  -> pure (Left (UePath pe))
            Right sp -> runRemoteShellText mSink runner sshCfg (buildRgCmd pat (Just sp))
    , uioShellExecEnv = \mSink extras cmd mCwd ->
       let prefixCd p = "cd " <> shellQuote p <> " && "
           cmdText = T.pack (T.unpack (textShellCommand cmd))
       in case mCwd of
         Nothing ->
           if hasSecretExtras extras
             then runRemoteShellStdinEnv mSink runner sshCfg
                    (T.pack (prefixCd wsRootPath)) extras cmdText
             else runRemoteShellTextEnv mSink runner sshCfg
                    (T.pack (prefixCd wsRootPath)) extras cmdText
         Just rp ->
           case mkSafePathRemote (wsRootFromCfg sshCfg) (T.unpack (getRemotePath rp)) of
             Left pe  -> pure (Left (UePath pe))
             Right sp ->
               let cdPart = T.pack ("cd " <> shellQuote (getSafePath sp) <> " && ")
               in if hasSecretExtras extras
                    then runRemoteShellStdinEnv mSink runner sshCfg cdPart extras cmdText
                    else runRemoteShellTextEnv mSink runner sshCfg cdPart extras cmdText
    , uioShellExecGitEnv = \mSink extras _mKnownHosts cmd mCwd ->
        let localEnv = [ (k, v) | (k, v) <- extras
                      , k == "SSH_AUTH_SOCK" || k == "SSH_AGENT_PID"
                      ]
            remoteExtras = [ (k, v) | (k, v) <- extras
                           , k /= "SSH_AUTH_SOCK"
                           , k /= "SSH_AGENT_PID"
                           ]
            remoteEnvPrefix = T.pack (renderEnvPrefix remoteExtras)
        in case mCwd of
          Nothing ->
            let prefixCd = "cd " <> shellQuote wsRootPath <> " && "
                fullCmd = T.pack prefixCd <> remoteEnvPrefix <> T.pack (T.unpack (textShellCommand cmd))
            in runRemoteShellForwardingEnvText mSink runner sshCfg localEnv fullCmd
          Just rp ->
            case mkSafePathRemote (wsRootFromCfg sshCfg) (T.unpack (getRemotePath rp)) of
              Left pe  -> pure (Left (UePath pe))
              Right sp ->
                let cdCmd = "cd " <> shellQuote (getSafePath sp) <> " && "
                    fullCmd = T.pack cdCmd <> remoteEnvPrefix <> T.pack (T.unpack (textShellCommand cmd))
                in runRemoteShellForwardingEnvText mSink runner sshCfg localEnv fullCmd
     , uioBinExecEnv = \mSink extras cs bin bargs mCwd ->
         let argv' = T.unpack (textBinName bin) : map (T.unpack . textBinArg) bargs
         in case resolveBinCwd (wsRootFromCfg sshCfg) mCwd of
            Left pe  -> pure (Left (UePath pe))
            Right cwdPath ->
              if wantsRemoteCapture cs
                then runRemoteCapture mSink runner sshCfg cs cwdPath argv' extras
                       (credentialPayload extras)
                else let cdPart = T.pack ("cd " <> shellQuote cwdPath <> " && ")
                         cmd = T.pack (T.unpack (T.intercalate " " (map (T.pack . shellQuote) argv')))
                     in remotePlain cs
                          (if hasSecretExtras extras
                             then runRemoteShellStdinEnv mSink runner sshCfg cdPart extras cmd
                             else runRemoteShellTextEnv mSink runner sshCfg cdPart extras cmd)
    , uioBinExecGitEnv = \mSink extras _mKnownHosts cs bin bargs mCwd ->
        let localEnv = [ (k, v) | (k, v) <- extras
                      , k == "SSH_AUTH_SOCK" || k == "SSH_AGENT_PID"
                      ]
            remoteExtras = [ (k, v) | (k, v) <- extras
                           , k /= "SSH_AUTH_SOCK"
                           , k /= "SSH_AGENT_PID"
                           ]
            argv' = T.unpack (textBinName bin) : map (T.unpack . textBinArg) bargs
            remoteEnvPrefix = T.pack (renderEnvPrefix remoteExtras)
        in case resolveBinCwd (wsRootFromCfg sshCfg) mCwd of
           Left pe  -> pure (Left (UePath pe))
           Right cwdPath ->
             let cdPart = T.pack ("cd " <> shellQuote cwdPath <> " && ")
                 cmd = T.pack (T.unpack (T.intercalate " " (map (T.pack . shellQuote) argv')))
             in if wantsRemoteCapture cs
                  then runRemoteCapture mSink runner sshCfg cs cwdPath argv' remoteExtras
                         (credentialPayload extras)
                  else remotePlain cs
                  (runRemoteShellForwardingEnvText mSink runner sshCfg localEnv
                     (cdPart <> remoteEnvPrefix <> cmd))
    , uioWriteUpload = writeUploadRemote sshCfg runner
    , uioReadUpload = readUploadRemote sshCfg runner
   }

mkRemoteUntrustedIOStub :: UntrustedIO
mkRemoteUntrustedIOStub = UntrustedIO
  { uioReadFile    = \_ _      -> pure (Left (UeExec ExecNotImplemented))
  , uioWriteFile   = \_ _ _ _ -> pure (Left (UeExec ExecNotImplemented))
  , uioPatchFile   = \_ _      -> pure (Left (UeExec ExecNotImplemented))
  , uioShellExec   = \_ _ _    -> pure (Left (UeExec ExecNotImplemented))
  , uioBinExec     = \_ _ _ _ _ -> pure (Left (UeExec ExecNotImplemented))
  , uioProcessList = \_         -> pure (Left (UeExec ExecNotImplemented))
  , uioProcessKill = \_ _       -> pure (Left (UeExec ExecNotImplemented))
  , uioSearchFiles = \_ _ _ _   -> pure (Left (UeExec ExecNotImplemented))
  , uioShellExecEnv = \_ _ _ _  -> pure (Left (UeExec ExecNotImplemented))
  , uioShellExecGitEnv = \_ _ _ _ _ -> pure (Left (UeExec ExecNotImplemented))
  , uioBinExecEnv   = \_ _ _ _ _ _ -> pure (Left (UeExec ExecNotImplemented))
  , uioBinExecGitEnv = \_ _ _ _ _ _ _ -> pure (Left (UeExec ExecNotImplemented))
  , uioWriteUpload = \_ _       -> pure (Left (UeExec ExecNotImplemented))
  , uioReadUpload  = \_ _       -> pure (Left (UeExec ExecNotImplemented))
  }

mkRemoteUntrustedIOStubWithReason :: Text -> UntrustedIO
mkRemoteUntrustedIOStubWithReason reason =
  let err = UeExec (ExecNotImplementedReason reason)
  in UntrustedIO
  { uioReadFile    = \_ _      -> pure (Left err)
  , uioWriteFile   = \_ _ _ _ -> pure (Left err)
  , uioPatchFile   = \_ _      -> pure (Left err)
  , uioShellExec   = \_ _ _    -> pure (Left err)
  , uioBinExec     = \_ _ _ _ _ -> pure (Left err)
  , uioProcessList = \_         -> pure (Left err)
  , uioProcessKill = \_ _       -> pure (Left err)
  , uioSearchFiles = \_ _ _ _   -> pure (Left err)
  , uioShellExecEnv = \_ _ _ _  -> pure (Left err)
  , uioShellExecGitEnv = \_ _ _ _ _ -> pure (Left err)
  , uioBinExecEnv   = \_ _ _ _ _ _ -> pure (Left err)
  , uioBinExecGitEnv = \_ _ _ _ _ _ _ -> pure (Left err)
  , uioWriteUpload = \_ _       -> pure (Left err)
  , uioReadUpload  = \_ _       -> pure (Left err)
  }

wsRootFromCfg :: SshConfig -> WorkspaceRoot
wsRootFromCfg cfg = WorkspaceRoot (T.unpack (getRemotePath (scWorkspace cfg)))

-- | Resolve an optional cwd ('RemotePath') for BIN_EXEC into an absolute
-- 'FilePath' the executor can pass to the subprocess. Unlike
-- 'uioShellExec' (which confines ALL paths — relative and absolute —
-- under the workspace root via 'mkSafePathRemote'), BIN_EXEC treats an
-- ABSOLUTE cwd as a pass-through (the operator explicitly chose an
-- out-of-workspace directory); a RELATIVE cwd is SafePath-confined under
-- the workspace root (the default untrusted-confinement contract).
--
--   * 'Nothing' → the workspace root itself (the one-root invariant).
--   * 'Just rp' (absolute) → the path verbatim (no confinement).
--   * 'Just rp' (relative) → 'mkSafePathRemote'-confined under the root;
--     a @..@ escape or blocked name is rejected with 'Left'.
resolveBinCwd :: WorkspaceRoot -> Maybe RemotePath -> Either PathError FilePath
resolveBinCwd wsRoot mCwd =
  case mCwd of
    Nothing   -> Right wsRootPath
    Just rp ->
      let rel = T.unpack (getRemotePath rp)
      in if isAbsolute rel
           then Right rel
           else getSafePath <$> mkSafePathRemote wsRoot rel
  where
    wsRootPath = case mkSafePathRemote wsRoot "." of
      Right sp -> getSafePath sp
      Left _   -> "/nonexistent-workdir-fail-closed"

shellQuote :: String -> String
shellQuote s = "'" <> go s <> "'"
  where
    go []         = []
    go ('\'':rest) = "'\\''" <> go rest
    go (c:rest)    = c : go rest

renderEnvPrefix :: [(String, String)] -> String
renderEnvPrefix extras =
  if null extras
    then ""
    else "env " <> unwords [ k <> "=" <> shellQuote v | (k, v) <- extras ] <> " "

shellCmd :: Text -> Either UntrustedErr ShellCommand
shellCmd t = case mkShellCommand t of
  Left _  -> Left (UeExec ExecNotImplemented)
  Right c -> Right c

runRemoteShellForwardingEnvText
  :: Maybe OutputSink -> RemoteRunner -> SshConfig -> [(String, String)] -> Text
  -> IO (Either UntrustedErr Text)
runRemoteShellForwardingEnvText mSink runner cfg localEnv cmdText =
  case shellCmd cmdText of
    Left e    -> pure (Left e)
    Right cmd -> do
      let argv = sshExecArgvForwarding cfg (textShellCommand cmd)
      logExecDebug "[remote ssh -A]" argv Nothing localEnv
      res <- runRemoteEnv runner mSink localEnv argv
      pure (either (Left . UeExec) Right res)

runRemoteShellText
  :: Maybe OutputSink -> RemoteRunner -> SshConfig -> Text -> IO (Either UntrustedErr Text)
runRemoteShellText mSink runner cfg cmdText =
  case shellCmd cmdText of
    Left e    -> pure (Left e)
    Right cmd -> do
      let argv = sshExecArgv cfg (textShellCommand cmd)
      logExecDebug "[remote ssh]" argv Nothing []
      res <- runRemoteShell mSink runner cfg cmd
      pure (either (Left . UeExec) Right res)

-- | Like 'runRemoteShellText' but with env overrides applied to the
-- SUBPROCESS. The caller supplies the @cd@ prefix and the command SEPARATELY;
-- the composed remote command is @\<cdPart\>env K='V' … \<cmd\>@ so the vars
-- scope to the trailing command — NOT to the @cd@.
--
-- Placement is security-relevant (the PAT-clone bug): a POSIX shell scopes a
-- leading @env@ assignment only to the single command that follows it, so an
-- env prefix BEFORE @\<cd\> && \<cmd\>@ binds nothing for @\<cmd\>@. This
-- mirrors the deploy-key path ('uioShellExecGitEnv'), which composes
-- @cd … && env … git …@ for the same reason.
--
-- The 'logExecDebug' call receives the command WITHOUT the env prefix and
-- the extras SEPARATELY so 'redactEnv' can redact secret-bearing keys before
-- rendering (design §3.7): the logged message must not contain any value
-- from a key in 'secretEnvKeys'.
runRemoteShellTextEnv
  :: Maybe OutputSink -> RemoteRunner -> SshConfig -> Text -> [(String, String)] -> Text
  -> IO (Either UntrustedErr Text)
runRemoteShellTextEnv mSink runner cfg cdPart extras cmd =
  let envPrefix = T.pack (renderEnvPrefix extras)
      fullCmdText = cdPart <> envPrefix <> cmd
      logCmdText = cdPart <> cmd
  in case shellCmd fullCmdText of
       Left e     -> pure (Left e)
       Right full -> do
         logCmd <- case shellCmd logCmdText of
           Left _   -> pure full
           Right l  -> pure l
         let argv = sshExecArgv cfg (textShellCommand logCmd)
         logExecDebug "[remote ssh]" argv Nothing extras
         res <- runRemoteShell mSink runner cfg full
         pure (either (Left . UeExec) Right res)

-- | Run a remote command with secret-bearing env vars piped over SSH
-- stdin (NOT embedded in the command string). Used by
-- 'uioShellExecEnv'/'uioBinExecEnv' when the extras contain any key in
-- 'secretEnvKeys' (GH_TOKEN, GIT_CONFIG_PARAMETERS, etc.).
--
-- The remote command is wrapped in a POSIX @sh -c@ that reads one
-- newline-separated value per @read -r KEY@, exports them, then @exec@s
-- the target command. The stdin payload is the raw values joined by
-- newlines (no shell quoting — @read -r@ handles arbitrary bytes except
-- NUL/newline, which tokens never contain).
--
-- Security: the secret values travel over the SSH channel's stdin pipe
-- (encrypted in transit, kernel-owned memory on both ends). They never
-- appear in the command string, so they are NOT visible in:
--   * the local @ssh@ process's argv (@\/proc\/<pid>\/cmdline@)
--   * the remote shell's command line (@\/proc@ on the untrusted machine)
--   * shell history (SSH commands are non-interactive)
--
-- The @cd@ prefix runs BEFORE the @sh -c@ wrapper (it's in the outer
-- command string, not inside the @sh -c@), so the cwd is set by the
-- remote shell before the inner @sh -c@ execs the target command. The
-- @exec@ replaces the inner shell, so the target command inherits the
-- cwd + the exported env vars.
--
-- The 'logExecDebug' call receives the command WITHOUT the secret
-- values (they're on stdin, not in the command string) and the extras
-- with redacted values (so the log shows which keys were set, not their
-- values). The stdin payload itself is NEVER logged.
runRemoteShellStdinEnv
  :: Maybe OutputSink -> RemoteRunner -> SshConfig -> Text -> [(String, String)] -> Text
  -> IO (Either UntrustedErr Text)
runRemoteShellStdinEnv mSink runner cfg cdPart extras cmd =
  let keys = map fst extras
      readCmds = T.intercalate "; " (map (\k -> T.pack ("read -r " <> k)) keys)
      exportList = T.unwords (map T.pack keys)
      escapedCmd = T.replace "'" "'\\''" cmd
      innerCmd = "sh -c '" <> readCmds <> "; export " <> exportList
                 <> "; exec " <> escapedCmd <> "'"
      fullCmdText = cdPart <> innerCmd
      stdinPayload = BS.intercalate (BS.singleton 10) (map (TE.encodeUtf8 . T.pack . snd) extras) <> BS.singleton 10
  in case shellCmd fullCmdText of
       Left e     -> pure (Left e)
       Right full -> do
         let argv = sshExecArgv cfg (textShellCommand full)
         logExecDebug "[remote ssh -stdin]" argv Nothing extras
         res <- runRemoteStdin runner mSink argv stdinPayload
         pure (either (Left . UeExec) Right res)

lineWindowFromText :: Text -> LineWindow
lineWindowFromText txt =
  let ls = T.lines txt
      n  = length ls
  in LineWindow
       { lwLines     = ls
       , lwStart     = 0
       , lwEnd       = n
       , lwTotal     = n
       , lwHasMore   = False
       , lwTruncated = False
       }
