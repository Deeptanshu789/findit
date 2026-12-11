-- Atomic analysis claims prevent duplicate concurrent OCR work.
-- A processing claim may be reclaimed after 10 minutes if an invocation died.

ALTER TABLE public.items
  ADD COLUMN IF NOT EXISTS analysis_claim_id uuid,
  ADD COLUMN IF NOT EXISTS analysis_claimed_at timestamptz;

CREATE INDEX IF NOT EXISTS idx_items_analysis_claimed_at
  ON public.items (analysis_claimed_at)
  WHERE status = 'processing'
    AND analysis_claimed_at IS NOT NULL;

CREATE OR REPLACE FUNCTION public.claim_item_analysis(
  p_item_id uuid,
  p_owner_id uuid,
  p_claim_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_claimed boolean := false;
BEGIN
  IF p_item_id IS NULL
     OR p_owner_id IS NULL
     OR p_claim_id IS NULL THEN
    RETURN false;
  END IF;

  WITH claimed AS (
    UPDATE public.items
    SET
      status = 'processing',
      error_code = NULL,
      analysis_claim_id = p_claim_id,
      analysis_claimed_at = pg_catalog.clock_timestamp()
    WHERE id = p_item_id
      AND owner_id = p_owner_id
      AND (
        status = 'failed'
        OR (
          status = 'processing'
          AND (
            analysis_claim_id IS NULL
            OR analysis_claimed_at IS NULL
            OR analysis_claimed_at <
              pg_catalog.clock_timestamp() - interval '10 minutes'
          )
        )
      )
    RETURNING id
  )
  SELECT EXISTS (SELECT 1 FROM claimed)
  INTO v_claimed;

  RETURN v_claimed;
END;
$$;

REVOKE ALL ON FUNCTION
  public.claim_item_analysis(uuid, uuid, uuid)
  FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION
  public.claim_item_analysis(uuid, uuid, uuid)
  TO service_role;
