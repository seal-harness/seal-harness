module Seal.Types.Command
  ( Command(..)
  , AccessControlAction(..)
  , EnrollOptions(..)
  , ConfigureOptions(..)
  , AnalyzeOptions(..)
  , pCommand
  ) where

import Data.Text (Text)
import Data.Text qualified as T
import Options.Applicative

import Seal.Security.Policy (AutonomyLevel (..))

data Command
  = CommandNoOp
  | CommandTui AutonomyLevel
  | CommandServe AutonomyLevel (Maybe FilePath) Bool
  | CommandAccessControl AccessControlAction
  | CommandGenOpenApi
  | CommandAnalyze !AnalyzeOptions
  deriving (Eq, Show)

data AccessControlAction
  = AcStatus
  | AcEnroll !EnrollOptions
  | AcConfigure !ConfigureOptions
  | AcDisable !Bool
  | AcReset
  | AcMigrateCredentials !Bool
  deriving (Eq, Show)

data ConfigureOptions = ConfigureOptions
  { coHost     :: !(Maybe Text)
  , coPort     :: !(Maybe Text)
  , coTls      :: !Bool
  , coNoTls    :: !Bool
  , coTlsCert  :: !(Maybe FilePath)
  , coTlsKey   :: !(Maybe FilePath)
  , coTlsHosts :: ![Text]
  , coOrigin   :: !(Maybe Text)
  , coRpId     :: !(Maybe Text)
  } deriving (Eq, Show)

data AnalyzeOptions = AnalyzeOptions
  { aoSessionDir :: ![FilePath]
  , aoCsv        :: !(Maybe FilePath)
  , aoTop        :: !Int
  } deriving (Eq, Show)

pAnalyze :: Parser AnalyzeOptions
pAnalyze = AnalyzeOptions
  <$> many (strOption
        ( long "session-dir"
       <> short 's'
       <> metavar "DIR"
       <> help "A session directory (repeatable; at least one required)" ))
  <*> optional (strOption
        ( long "csv"
       <> metavar "FILE"
       <> help "Also write the CSV to FILE; '-' means stdout" ))
  <*> option auto
        ( long "top"
       <> metavar "N"
       <> value 15
       <> showDefault
       <> help "How many rows each top-N table lists (0 omits the list)" )

data EnrollOptions = EnrollOptions
  { eoTtl     :: !(Maybe String)
  , eoNoToken :: !Bool
  , eoForce   :: !Bool
  , eoCancel  :: !Bool
  } deriving (Eq, Show)

pCommand :: Parser Command
pCommand = hsubparser
  $  command "tui" (info (CommandTui <$> pAutonomy)
                         (progDesc "Start the interactive terminal UI (TUI)"))
  <> command "serve" (info (CommandServe <$> pAutonomy <*> pStaticDir <*> pNoEnrollmentToken)
                            (progDesc "Run the web gateway server"))
  <> command "access-control"
       (info (pAccessControl <**> helper)
             (progDesc "Manage passkey access control (security.toml, credentials.toml)"))
  <> command "gen-openapi" (info (pure CommandGenOpenApi)
                                  (progDesc "Print the OpenAPI 3.1 spec (JSON) to stdout"))
  <> command "analyze" (info (CommandAnalyze <$> pAnalyze)
                              (progDesc "Analyze a session: where the time went, its context, and its truncations"))

pAccessControl :: Parser Command
pAccessControl = CommandAccessControl <$> hsubparser
  (  command "status"
       (info (pure AcStatus)
             (progDesc "Print the access-control mode, origin and enrolled credentials"))
  <> command "enroll"
       (info (AcEnroll <$> pEnroll)
             (progDesc "Mint a one-time enrollment grant (token on stdout, hints on stderr)"))
  <> command "configure"
       (info (AcConfigure <$> pConfigure)
             (progDesc "Set the gateway bind host/port, TLS and passkey origin before first enrollment"))
  <> command "disable"
       (info (AcDisable <$> pDisableConfirm)
             (progDesc "Turn access control off, keeping credentials (requires --yes)"))
  <> command "reset"
       (info (AcReset <$ pResetConfirm)
             (progDesc "Remove the credentials and the section so you can re-enroll (requires --yes)"))
  <> command "migrate-credentials"
       (info (AcMigrateCredentials <$> pMigrateForce <* pMigrateConfirm)
             (progDesc "Move passkeys out of security.toml into credentials.toml (requires --yes)"))
  )

pEnroll :: Parser EnrollOptions
pEnroll = EnrollOptions
  <$> optional (strOption
        ( long "ttl"
       <> metavar "N[s|m|h]"
       <> help "Grant lifetime, e.g. 90s, 10m, 1h (default 10m, window 5m; 30s-24h)"
       ))
  <*> switch
        ( long "no-token"
       <> help "Mint a loopback-only enrollment window instead of a token (bootstrap only)"
        )
  <*> switch
        ( long "force"
       <> help "Replace an outstanding grant instead of refusing"
        )
  <*> switch
        ( long "cancel"
       <> help "Drop the outstanding grant, its claims and its token file"
        )

pConfigure :: Parser ConfigureOptions
pConfigure = ConfigureOptions
  <$> optionalText "host" "HOST" "Bind host (a name, an address, or 0.0.0.0 for every interface)"
  <*> optionalText "port" "PORT"
        "Bind port (1-65535); must match the port clients use"
  <*> switch
        ( long "tls"
       <> help "Serve HTTPS (with --tls-cert/--tls-key, or a generated self-signed pair)"
        )
  <*> switch
        ( long "no-tls"
       <> help "Serve HTTP; clears tls_cert, tls_key and tls_hosts"
        )
  <*> optionalFilePath "tls-cert" "PATH" "PEM certificate chain (implies TLS)"
  <*> optionalFilePath "tls-key" "PATH" "PEM private key (implies TLS)"
  <*> many (T.pack <$> strOption
        ( long "tls-host"
       <> metavar "NAME"
       <> help "Replace the generated certificate's SAN names (repeatable; requires TLS)"
        ))
  <*> optionalText "origin" "URL"
        "External origin clients use (https://name[:port]); also allowlisted for the WebSocket"
  <*> optionalText "rp-id" "DOMAIN"
        "WebAuthn relying-party id (defaults to the origin host)"
  where
    optionalText longName meta desc =
      (T.pack <$>) <$> optional (strOption
        ( long longName <> metavar meta <> help desc ))
    optionalFilePath longName meta desc =
      optional (strOption
        ( long longName <> metavar meta <> help desc ))

pMigrateForce :: Parser Bool
pMigrateForce = switch
  ( long "force"
 <> help "Drop the stale tables even if credentials.toml already exists (the store is never overwritten)"
  )

pMigrateConfirm :: Parser ()
pMigrateConfirm = flag' ()
  ( long "yes"
 <> help "Confirm rewriting security.toml"
  )

pResetConfirm :: Parser AccessControlAction
pResetConfirm = flag' AcReset
  ( long "yes"
 <> help "Confirm removing the access_control section (anyone who can reach the gateway can re-enroll)"
  )

pDisableConfirm :: Parser Bool
pDisableConfirm = switch
  ( long "yes"
 <> help "Confirm turning access control off (anyone who can reach the gateway gets full control)"
  )

pAutonomy :: Parser AutonomyLevel
pAutonomy = flag Supervised Full
  ( long "yolo"
  <> help "Bypass the approval gate so untrusted opcodes run without prompting (ACK audit still recorded)"
  )

pStaticDir :: Parser (Maybe FilePath)
pStaticDir = optional (strOption
  ( long "static-dir"
  <> metavar "DIR"
  <> help "Serve static UI assets from DIR instead of the embedded bundle (dev mode)"
  ))

pNoEnrollmentToken :: Parser Bool
pNoEnrollmentToken = switch
  ( long "no-enrollment-token"
  <> help "Skip the enrollment token on first run (for a gateway behind a firewall/VPN)"
  )
