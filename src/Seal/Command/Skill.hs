{-# LANGUAGE OverloadedStrings #-}
module Seal.Command.Skill
  ( skillCommandSpec
  , renderSkillLine
  , renderSkillInfo
  , skillLoadFollowUpText
  ) where

import Data.Aeson (object, (.=))
import Data.Maybe (fromMaybe)
import Data.List (sortBy)
import Data.Ord (comparing)
import Data.Text (Text)
import Data.Text qualified as T
import Options.Applicative

import Seal.Channel.Caps (ChannelCaps (..))
import Seal.Command.Call
  ( CallDispatcher, renderDispatchError, renderOpResult )
import Seal.Command.Spec
  ( Availability (..), CommandAction (..), CommandGroup (..)
  , CommandName (..), CommandSpec (..) )
import Seal.Core.Types (OpName (..))
import Seal.ISA.Opcode (OpResult (..))
import Seal.Skills.Backend (SkillBackend (..))
import Seal.Skills.Types (Skill (..), mkSkillId, skillIdText)
import Seal.Agent.Injection (Injection (..), injectionMarker)

skillLoadFollowUpText :: Text
skillLoadFollowUpText = injectionMarker InSkillFollowUp

skillCommandSpec :: SkillBackend -> CallDispatcher -> CommandSpec
skillCommandSpec backend dispatcher = CommandSpec
  { csName         = CommandName "skill"
  , csAliases      = []
  , csGroup        = GroupSkills
  , csSynopsis     = "List defined skills, show one skill's body, or load one into the session"
  , csParserInfo   = skillParserInfo backend dispatcher
  , csAvailability = InteractiveOnly
  }

skillParserInfo :: SkillBackend -> CallDispatcher -> ParserInfo CommandAction
skillParserInfo backend dispatcher =
  info (skillParser backend dispatcher <**> helper)
    (  progDesc "Inspect or load agent skills"
    <> header   "skill — list, show, or load a skill"
    )

skillParser :: SkillBackend -> CallDispatcher -> Parser CommandAction
skillParser backend dispatcher = hsubparser
  (  command "list"
       (info (pure (listCmd backend)) (progDesc "List all defined skills (id + description)"))
  <> command "info"
       (info (infoCmd backend <$> skillArg)
             (progDesc "Show one skill's full body"))
  <> command "load"
       (info (loadCmd dispatcher <$> skillArg <*> messageArg)
             (progDesc "Load one skill into the current session, with an optional trailing message"))
  <> metavar "COMMAND"
  )

skillArg :: Parser Text
skillArg = T.pack <$> strArgument (metavar "SKILL" <> help "Skill id (e.g. greet)")

messageArg :: Parser Text
messageArg = T.intercalate " " . map T.pack <$> many (strArgument (metavar "MESSAGE..." <> help "Optional message appended after the skill body"))

listCmd :: SkillBackend -> CommandAction
listCmd backend = CommandAction $ \caps -> do
  skills <- sbList backend
  if null skills
    then ccSend caps "no skills defined"
    else mapM_ (ccSend caps . renderSkillLine) (sortSkills skills)
  pure Nothing

sortSkills :: [Skill] -> [Skill]
sortSkills = sortBy (comparing (\s -> (fromMaybe "" (skGroup s), skillIdText (skId s))))

infoCmd :: SkillBackend -> Text -> CommandAction
infoCmd backend raw = CommandAction $ \caps ->
  case mkSkillId raw of
    Left err -> ccSend caps err >> pure Nothing
    Right sid -> do
      mSkill <- sbRead backend sid
      case mSkill of
        Nothing -> ccSend caps ("skill not found: " <> skillIdText sid) >> pure Nothing
        Just s  -> mapM_ (ccSend caps) (renderSkillInfo s) >> pure Nothing

loadCmd :: CallDispatcher -> Text -> Text -> CommandAction
loadCmd dispatcher raw message = CommandAction $ \caps -> do
  ccSend caps ("$ /skill load " <> raw)
  case mkSkillId raw of
    Left err -> ccSend caps err >> pure Nothing
    Right sid -> do
      let input = object
            [ "action" .= ("load" :: Text)
            , "id" .= skillIdText sid
            , "message" .= message
            ]
      res <- dispatcher (OpName "SKILL_MANAGE") input
      case res of
        Left e  -> do
          ccSend caps (renderDispatchError e)
          pure Nothing
        Right r
          | orIsError r -> do
              mapM_ (ccSend caps) (renderOpResult r)
              pure Nothing
          | otherwise   ->
              let turnText = if T.null (T.strip message)
                               then skillLoadFollowUpText
                               else message
              in pure (Just turnText)

renderSkillLine :: Skill -> Text
renderSkillLine s =
  "[" <> skillIdText (skId s) <> "] " <> skDescription s

renderSkillInfo :: Skill -> [Text]
renderSkillInfo s =
  [ "id:          " <> skillIdText (skId s)
  , "description: " <> skDescription s
  , "updated:     " <> T.pack (show (skUpdatedAt s))
  , "session:     " <> T.pack (show (skSession s))
  , ""
  , skBody s
  ]
