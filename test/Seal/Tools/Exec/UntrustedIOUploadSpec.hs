{-# LANGUAGE OverloadedStrings #-}
-- | Storing and reading attached files through 'UntrustedIO', on the local
-- arm (a temp workspace) and the remote arm (a recording SSH runner).
module Seal.Tools.Exec.UntrustedIOUploadSpec (spec) where

import Data.ByteString qualified as BS
import Data.IORef
import Data.List (isInfixOf)
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory (createDirectory, createDirectoryLink, createFileLink, doesFileExist, listDirectory)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Attachment (UploadName, attachmentBytesCeiling, mkUploadName)
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Tools.Exec.Remote (mkFakeRemoteRunnerRecording)
import Seal.Tools.Exec.Types (MachineKey (..), ExecError, RemotePath, SshConfig (..), mkRemotePath, mkSshHost, mkSshUser)
import Seal.Tools.Exec.UntrustedIO
  ( UntrustedErr (..), UntrustedIO (..), mkLocalUntrustedIO, mkRemoteUntrustedIO )

uploadName :: Text -> UploadName
uploadName t = either (error . T.unpack) id (mkUploadName t)

isLeftE :: Either a b -> Bool
isLeftE = either (const True) (const False)

spec :: Spec
spec = describe "Seal.Tools.Exec.UntrustedIO uploads" $ do
  describe "local arm" $ do
    it "stores the bytes under uploads/ and reads them back" $
      withSystemTempDirectory "seal-upload" $ \ws -> do
        let uio = mkLocalUntrustedIO (WorkspaceRoot ws)
        r <- uioWriteUpload uio (uploadName "abc-a.bin") (BS.pack [0, 1, 2, 255])
        r `shouldBe` Right "uploads/abc-a.bin"
        BS.readFile (ws </> "uploads" </> "abc-a.bin") `shouldReturn` BS.pack [0, 1, 2, 255]
        uioReadUpload uio (uploadName "abc-a.bin") 100 `shouldReturn` Right (BS.pack [0, 1, 2, 255])

    it "never overwrites an existing file" $
      withSystemTempDirectory "seal-upload" $ \ws -> do
        let uio = mkLocalUntrustedIO (WorkspaceRoot ws)
        _ <- uioWriteUpload uio (uploadName "abc-a.txt") "first"
        r <- uioWriteUpload uio (uploadName "abc-a.txt") "second"
        r `shouldSatisfy` isLeftE
        BS.readFile (ws </> "uploads" </> "abc-a.txt") `shouldReturn` "first"

    it "refuses an uploads folder that is a symlink and writes nothing outside" $
      withSystemTempDirectory "seal-upload" $ \tmp -> do
        let ws = tmp </> "ws"
            outside = tmp </> "outside"
        createDirectory ws
        createDirectory outside
        createDirectoryLink outside (ws </> "uploads")
        let uio = mkLocalUntrustedIO (WorkspaceRoot ws)
        r <- uioWriteUpload uio (uploadName "abc-a.txt") "x"
        r `shouldSatisfy` isLeftE
        listDirectory outside `shouldReturn` []

    it "does not write through a symlink at the target name" $
      withSystemTempDirectory "seal-upload" $ \tmp -> do
        let ws = tmp </> "ws"
            victim = tmp </> "victim.txt"
        createDirectory ws
        createDirectory (ws </> "uploads")
        BS.writeFile victim "keep"
        createFileLink victim (ws </> "uploads" </> "abc-a.txt")
        let uio = mkLocalUntrustedIO (WorkspaceRoot ws)
        r <- uioWriteUpload uio (uploadName "abc-a.txt") "evil"
        r `shouldSatisfy` isLeftE
        BS.readFile victim `shouldReturn` "keep"

    it "refuses content over the attachment limit" $
      withSystemTempDirectory "seal-upload" $ \ws -> do
        let uio = mkLocalUntrustedIO (WorkspaceRoot ws)
        r <- uioWriteUpload uio (uploadName "abc-big") (BS.replicate (attachmentBytesCeiling + 1) 0)
        r `shouldBe` Left (UeBounded attachmentBytesCeiling)
        doesFileExist (ws </> "uploads" </> "abc-big") `shouldReturn` False

    it "refuses to read a file over the given limit" $
      withSystemTempDirectory "seal-upload" $ \ws -> do
        let uio = mkLocalUntrustedIO (WorkspaceRoot ws)
        _ <- uioWriteUpload uio (uploadName "abc-a.txt") "0123456789"
        uioReadUpload uio (uploadName "abc-a.txt") 5 `shouldReturn` Left (UeBounded 5)

  describe "remote arm" $ do
    it "sends the bytes on stdin to a no-clobber write under the workspace" $ do
      calls <- newIORef []
      let uio = mkRemoteUntrustedIO sshCfg (mkFakeRemoteRunnerRecording calls stored)
      r <- uioWriteUpload uio (uploadName "abc-a.png") "PNGDATA"
      r `shouldBe` Right "uploads/abc-a.png"
      recorded <- readIORef calls
      case recorded of
        [(argv, mStdin)] -> do
          mStdin `shouldBe` Just "PNGDATA"
          let cmd = concat argv
          cmd `shouldSatisfy` isInfixOf "set -C"
          cmd `shouldSatisfy` isInfixOf "test ! -L '/srv/agent-workspace/uploads'"
          cmd `shouldSatisfy` isInfixOf "cat > '/srv/agent-workspace/uploads/abc-a.png'"
          cmd `shouldNotSatisfy` isInfixOf "PNGDATA"
        _ -> expectationFailure "expected exactly one SSH call"

    it "reports a failure when the remote command did not finish" $ do
      calls <- newIORef []
      let uio = mkRemoteUntrustedIO sshCfg (mkFakeRemoteRunnerRecording calls failed)
      r <- uioWriteUpload uio (uploadName "abc-a.png") "PNGDATA"
      r `shouldSatisfy` isLeftE
  where
    stored :: Either ExecError Text
    stored = Right "seal-upload-stored"
    failed :: Either ExecError Text
    failed = Right "cannot overwrite existing file\n[exit code: 2]"

sshCfg :: SshConfig
sshCfg = SshConfig
  { scHost = either (error "fixture") id (mkSshHost "exec.internal")
  , scUser = either (error "fixture") id (mkSshUser "agent")
  , scPort = 22
  , scKey = MkNone
  , scKnownHosts = "/home/agent/.ssh/known_hosts"
  , scWorkspace = remotePath "/srv/agent-workspace"
  }

remotePath :: Text -> RemotePath
remotePath t = either (error . T.unpack) id (mkRemotePath t)
