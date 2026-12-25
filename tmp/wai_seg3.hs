{-# LANGUAGE OverloadedStrings #-}
import Network.HTTP.Types (decodePathSegments)
import qualified Data.ByteString.Char8 as BS

main :: IO ()
main = mapM_ p
  [ "/api/files/site/%2Fsrv%2Fwww/about/"
  , "/api/files/site/%2Fsrv%2Fwww/about"
  , "/api/files/site/%2Fsrv%2Fwww"
  , "/api/files/site/%2Fsrv%2Fwww/"
  , "/api/files/site/%2Fsrv%2Fwww/sub%2F.env"
  , "/api/files/site/%2Fsrv%2Fwww/a%2Fb.html"
  , "/api/files/site/%2Fsrv%2Fwww//about"
  ]
  where
    p s = putStrLn (BS.unpack s ++ " -> " ++ show (decodePathSegments s))
