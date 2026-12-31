{-# LANGUAGE CPP #-}
-- | Which build this is, for the setup wizard: a @-f remote-only-untrusted@
-- binary has no local untrusted executor, so the wizard must not offer local
-- execution at all.
--
-- One named place for the CPP flag, so nothing else needs to know about it.
module Seal.Gateway.Setup.Build (hardenBuild) where

-- | True in a @remote-only-untrusted@ build (the local executor is absent).
hardenBuild :: Bool
#if defined(REMOTE_ONLY_UNTRUSTED)
hardenBuild = True
#else
hardenBuild = False
#endif
