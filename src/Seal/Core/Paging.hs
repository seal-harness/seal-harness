module Seal.Core.Paging
  ( PageParams (..)
  , Page (..)
  , clamp
  , paginateDesc
  , pageSize
  , windowSize
  , paginate
  , defaultPageParams
  ) where

data PageParams = PageParams
  { ppFloor   :: !Int   -- ^ minimum page size (invariant: @1 <= ppFloor <= ppCeiling@)
  , ppCeiling :: !Int
  , ppCoeff   :: !Double -- ^ @A@ in @round(A * sqrt total)@ (invariant: @>= 0@)
  } deriving stock (Eq, Show)

data Page a = Page
  { pgItems   :: [a]
  , pgOffset  :: !Int
  , pgTotal   :: !Int
  , pgHasMore :: !Bool
  } deriving stock (Eq, Show)

clamp :: Int -> Int -> Int -> Int
clamp lo hi x = max lo (min hi x)

pageSize :: PageParams -> Int -> Int
pageSize (PageParams floor' ceiling' coeff) total =
  clamp floor' ceiling' (round (coeff * sqrt (fromIntegral total :: Double)))

windowSize :: PageParams -> Int -> Maybe Int -> Int
windowSize params@(PageParams _ ceiling' _) total mLimit =
  case mLimit of
    Nothing  -> pageSize params total
    Just lim -> clamp 1 ceiling' lim

paginate :: PageParams -> Int -> Maybe Int -> [a] -> Page a
paginate params offset mLimit items =
  let total   = length items
      offset' = clamp 0 total offset
      size    = windowSize params total mLimit
      window  = take size (drop offset' items)
  in Page
       { pgItems   = window
       , pgOffset  = offset'
       , pgTotal   = total
       , pgHasMore = offset' + length window < total
       }

paginateDesc :: PageParams -> Int -> Maybe Int -> [a] -> Page a
paginateDesc params offset mLimit items =
  let total      = length items
      size       = windowSize params total mLimit
      offset'    = clamp 0 total offset
      avail      = max 0 (total - offset')
      effStart   = max 0 (total - offset' - size)
      actualSize = min size avail
      window     = if offset' >= total
                     then []
                     else take actualSize (drop effStart items)
      hasMore    = not (null window) && effStart > 0
  in Page
       { pgItems   = window
       , pgOffset  = effStart
       , pgTotal   = total
       , pgHasMore = hasMore
       }
defaultPageParams :: PageParams
defaultPageParams = PageParams { ppFloor = 500, ppCeiling = 2000, ppCoeff = 0.0 }
