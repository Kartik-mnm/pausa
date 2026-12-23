-- Pausa Security & Architecture Hardening v2
-- Run once in Supabase Dashboard -> SQL Editor (Project: nzsuughnhmhsfodjmato)
-- AFTER supabase-hardening.sql. Safe to re-run.
--
-- Fixes from the 2026-12-23 launch-readiness audit:
--   1. Stock decrement is idempotent (Paid -> Pending -> Paid no longer
--      decrements twice) and overselling raises an error instead of silently
--      clamping stock to 0. Paid -> Cancelled restocks.
--   2. place_order validates name, email format and Indian mobile numbers
--      server-side, and normalises +91 / 0 phone prefixes.
--   3. track_orders matches phone numbers typed with a +91 / 0 prefix.
--   4. admin_users gets a self-read RLS policy so a legitimate admin can pass
--      the isAdmin() allowlist check, plus an is_admin() helper for policies.
--   5. Subscriber emails get a format check (NOT VALID: existing rows are not
--      scanned; validate later after cleaning any bad rows).
--
-- NOT covered here (needs Edge Functions / client input):
--   * Spam protection (Turnstile/hCaptcha + rate limiting) for place_order
--     and subscriber signup -- add with the Razorpay Edge Functions.
--   * Placeholder cleanup (support phone, FAQ internal note, sample orders
--     PSA-1001/PSA-1002) -- see the commented statements at the bottom.

-- ---------------------------------------------------------------------------
-- 1. Idempotent stock handling
-- ---------------------------------------------------------------------------
ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS stock_decremented boolean NOT NULL DEFAULT false;

-- Orders already Paid/Shipped/Delivered were decremented by the v1 trigger.
-- Review before running if any such order was marked Paid manually without
-- stock actually being deducted.
UPDATE public.orders
SET stock_decremented = true
WHERE status IN ('Paid', 'Shipped', 'Delivered')
  AND stock_decremented = false;

CREATE OR REPLACE FUNCTION public.handle_stock_on_status_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_needs_shipping boolean;
  v_stock integer;
BEGIN
  SELECT needs_shipping INTO v_needs_shipping
  FROM public.products WHERE id = NEW.product_id;

  IF NOT coalesce(v_needs_shipping, false) THEN
    RETURN NEW;
  END IF;

  -- Becoming Paid for the first time: decrement once, never oversell.
  IF NEW.status = 'Paid' AND NOT OLD.stock_decremented THEN
    SELECT stock INTO v_stock
    FROM public.products WHERE id = NEW.product_id FOR UPDATE;

    IF v_stock < NEW.quantity THEN
      RAISE EXCEPTION 'Not enough stock to mark order % as Paid (remaining: %, needed: %).',
        NEW.id, v_stock, NEW.quantity;
    END IF;

    UPDATE public.products
    SET stock = stock - NEW.quantity
    WHERE id = NEW.product_id;

    NEW.stock_decremented := true;
  END IF;

  -- Paid -> Cancelled: return the stock. (Shipped/Delivered cancellations do
  -- not auto-restock; handle those manually after the item comes back.)
  IF OLD.status = 'Paid' AND NEW.status = 'Cancelled' AND OLD.stock_decremented THEN
    UPDATE public.products
    SET stock = stock + NEW.quantity
    WHERE id = NEW.product_id;

    NEW.stock_decremented := false;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_decrement_stock_on_paid ON public.orders;
DROP TRIGGER IF EXISTS trg_handle_stock_on_status_change ON public.orders;
CREATE TRIGGER trg_handle_stock_on_status_change
  BEFORE UPDATE OF status ON public.orders
  FOR EACH ROW
  EXECUTE FUNCTION public.handle_stock_on_status_change();

-- ---------------------------------------------------------------------------
-- 2. place_order with server-side name/email/phone validation
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.place_order(
  p_product_id text,
  p_quantity integer,
  p_customer_name text,
  p_email text,
  p_phone text,
  p_address text DEFAULT '',
  p_pincode text DEFAULT '',
  p_payment_method text DEFAULT 'UPI'
)
RETURNS TABLE (
  id text,
  created_at timestamptz,
  product_name text,
  quantity integer,
  amount integer,
  customer_name text,
  payment_method text,
  status text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_prod public.products%ROWTYPE;
  v_settings public.site_settings%ROWTYPE;
  v_sub integer;
  v_ship integer := 0;
  v_total integer;
  v_order_id text;
  v_clean_phone text;
  v_clean_email text;
  v_clean_name text;
BEGIN
  IF p_payment_method NOT IN ('UPI', 'Card', 'NetBanking') THEN
    RAISE EXCEPTION 'Only online payments (UPI, Card, NetBanking) are accepted.';
  END IF;

  IF p_quantity IS NULL OR p_quantity < 1 OR p_quantity > 20 THEN
    RAISE EXCEPTION 'Quantity must be between 1 and 20.';
  END IF;

  v_clean_name := trim(coalesce(p_customer_name, ''));
  IF char_length(v_clean_name) < 2 OR char_length(v_clean_name) > 80 THEN
    RAISE EXCEPTION 'Please enter your full name.';
  END IF;

  v_clean_email := lower(trim(coalesce(p_email, '')));
  IF v_clean_email !~ '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'
     OR char_length(v_clean_email) > 254 THEN
    RAISE EXCEPTION 'Enter a valid email address.';
  END IF;

  v_clean_phone := regexp_replace(coalesce(p_phone, ''), '\D', '', 'g');
  IF char_length(v_clean_phone) = 12 AND left(v_clean_phone, 2) = '91' THEN
    v_clean_phone := right(v_clean_phone, 10);
  ELSIF char_length(v_clean_phone) = 11 AND left(v_clean_phone, 1) = '0' THEN
    v_clean_phone := right(v_clean_phone, 10);
  END IF;
  IF v_clean_phone !~ '^[6-9][0-9]{9}$' THEN
    RAISE EXCEPTION 'Enter a valid 10-digit Indian mobile number.';
  END IF;

  SELECT * INTO v_prod FROM public.products WHERE products.id = p_product_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Selected product not found.';
  END IF;

  IF v_prod.needs_shipping AND v_prod.stock < p_quantity THEN
    RAISE EXCEPTION 'Not enough stock available (remaining: %).', v_prod.stock;
  END IF;

  IF v_prod.needs_shipping THEN
    IF char_length(trim(coalesce(p_address, ''))) < 10 THEN
      RAISE EXCEPTION 'Please enter your full delivery address.';
    END IF;
    IF trim(coalesce(p_pincode, '')) !~ '^[0-9]{6}$' THEN
      RAISE EXCEPTION 'Enter a valid 6-digit pin code.';
    END IF;
  END IF;

  SELECT * INTO v_settings FROM public.site_settings WHERE site_settings.id = 1;
  v_sub := v_prod.price * p_quantity;
  IF v_prod.needs_shipping AND coalesce(v_settings.shipping_cost, 0) > 0
     AND (coalesce(v_settings.free_shipping_threshold, 0) <= 0 OR v_sub < v_settings.free_shipping_threshold) THEN
    v_ship := v_settings.shipping_cost;
  END IF;
  v_total := v_sub + v_ship;

  -- Stock is decremented only when the order first becomes Paid
  -- (see trg_handle_stock_on_status_change above).
  v_order_id := 'PSA-' || nextval('public.order_num_seq');

  INSERT INTO public.orders (
    id, product_id, product_name, quantity, amount,
    customer_name, email, phone, address, pincode, payment_method, status
  ) VALUES (
    v_order_id, v_prod.id, v_prod.name, p_quantity, v_total,
    v_clean_name, v_clean_email, v_clean_phone,
    CASE WHEN v_prod.needs_shipping THEN trim(p_address) ELSE '' END,
    CASE WHEN v_prod.needs_shipping THEN trim(p_pincode) ELSE '' END,
    p_payment_method,
    'Pending'
  );

  RETURN QUERY
  SELECT o.id, o.created_at, o.product_name, o.quantity, o.amount, o.customer_name, o.payment_method, o.status
  FROM public.orders o
  WHERE o.id = v_order_id;
END;
$$;

-- ---------------------------------------------------------------------------
-- 3. track_orders with +91 / 0 phone normalisation
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.track_orders(p_order_id text, p_contact text)
RETURNS TABLE (
  id text,
  created_at timestamptz,
  product_name text,
  quantity integer,
  amount integer,
  payment_method text,
  status text
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  WITH cleaned AS (
    SELECT
      lower(trim(coalesce(p_contact, ''))) AS contact,
      CASE
        WHEN char_length(regexp_replace(coalesce(p_contact, ''), '\D', '', 'g')) = 12
         AND left(regexp_replace(coalesce(p_contact, ''), '\D', '', 'g'), 2) = '91'
          THEN right(regexp_replace(coalesce(p_contact, ''), '\D', '', 'g'), 10)
        WHEN char_length(regexp_replace(coalesce(p_contact, ''), '\D', '', 'g')) = 11
         AND left(regexp_replace(coalesce(p_contact, ''), '\D', '', 'g'), 1) = '0'
          THEN right(regexp_replace(coalesce(p_contact, ''), '\D', '', 'g'), 10)
        ELSE regexp_replace(coalesce(p_contact, ''), '\D', '', 'g')
      END AS phone
  )
  SELECT o.id, o.created_at, o.product_name, o.quantity, o.amount, o.payment_method, o.status
  FROM public.orders o, cleaned c
  WHERE lower(o.id) = lower(trim(coalesce(p_order_id, '')))
    AND (
      lower(o.email) = c.contact
      OR (c.phone <> '' AND o.phone = c.phone)
    )
  ORDER BY o.created_at DESC
  LIMIT 1;
$$;

GRANT EXECUTE ON FUNCTION public.place_order(text, integer, text, text, text, text, text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.track_orders(text, text) TO anon, authenticated;

-- ---------------------------------------------------------------------------
-- 4. Admin allowlist self-read + is_admin() helper
-- ---------------------------------------------------------------------------
ALTER TABLE public.admin_users ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Admins can read own allowlist row" ON public.admin_users;
CREATE POLICY "Admins can read own allowlist row"
  ON public.admin_users
  FOR SELECT
  TO authenticated
  USING (auth.uid() = user_id);

CREATE OR REPLACE FUNCTION public.is_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()
  );
$$;

GRANT EXECUTE ON FUNCTION public.is_admin() TO authenticated;

-- ---------------------------------------------------------------------------
-- 5. Subscriber email format + helpful indexes
-- ---------------------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'subscribers_email_format_check'
  ) THEN
    ALTER TABLE public.subscribers
      ADD CONSTRAINT subscribers_email_format_check
      CHECK (email ~ '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$')
      NOT VALID;
  END IF;
END $$;
-- After removing any invalid existing rows, run:
-- ALTER TABLE public.subscribers VALIDATE CONSTRAINT subscribers_email_format_check;

CREATE INDEX IF NOT EXISTS idx_orders_status_created
  ON public.orders (status, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_orders_email_lower
  ON public.orders (lower(email));

-- ---------------------------------------------------------------------------
-- 6. Placeholder cleanup -- REVIEW, then uncomment and run with real values
-- ---------------------------------------------------------------------------
-- UPDATE public.site_settings SET phone = '+91 XXXXX XXXXX' WHERE id = 1;
-- UPDATE public.faqs
-- SET answer = 'UPI, credit/debit cards, and net banking. Payments are online only; Cash on Delivery is not available.'
-- WHERE question = 'Which payment methods work?';
-- DELETE FROM public.orders WHERE id IN ('PSA-1001', 'PSA-1002');

-- ---------------------------------------------------------------------------
-- Verification (read-only)
-- ---------------------------------------------------------------------------
-- select tgname from pg_trigger where tgname = 'trg_handle_stock_on_status_change' and not tgisinternal;
-- select column_name from information_schema.columns
--   where table_schema = 'public' and table_name = 'orders' and column_name = 'stock_decremented';
-- select policyname, roles, cmd from pg_policies
--   where schemaname = 'public' and tablename = 'admin_users';
-- select count(*) as admin_count from public.admin_users;
