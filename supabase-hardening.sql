-- Pausa Security & Architecture Hardening
-- Run this once in Supabase Dashboard -> SQL Editor (Project: nzsuughnhmhsfodjmato)

-- 1. Enforce online-only payments (remove COD)
UPDATE public.orders SET payment_method = 'UPI' WHERE payment_method = 'COD';
ALTER TABLE public.orders DROP CONSTRAINT IF EXISTS orders_payment_method_check;
ALTER TABLE public.orders
  ADD CONSTRAINT orders_payment_method_check
  CHECK (payment_method IN ('UPI', 'Card', 'NetBanking'));

-- 2. Harden place_order: reject COD, validate stock WITHOUT decrementing unpaid Pending orders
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
BEGIN
  IF p_payment_method NOT IN ('UPI', 'Card', 'NetBanking') THEN
    RAISE EXCEPTION 'Only online payments (UPI, Card, NetBanking) are accepted.';
  END IF;

  IF p_quantity IS NULL OR p_quantity < 1 OR p_quantity > 20 THEN
    RAISE EXCEPTION 'Quantity must be between 1 and 20.';
  END IF;

  SELECT * INTO v_prod FROM public.products WHERE products.id = p_product_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Selected product not found.';
  END IF;

  IF v_prod.needs_shipping AND v_prod.stock < p_quantity THEN
    RAISE EXCEPTION 'Not enough stock available (remaining: %).', v_prod.stock;
  END IF;

  v_clean_phone := regexp_replace(coalesce(p_phone, ''), '\D', '', 'g');
  IF v_clean_phone !~ '^[0-9]{10}$' THEN
    RAISE EXCEPTION 'Enter a valid 10-digit phone number.';
  END IF;

  IF v_prod.needs_shipping THEN
    IF char_length(trim(coalesce(p_address, ''))) = 0 THEN
      RAISE EXCEPTION 'Delivery address is required for hardcopy orders.';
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

  -- Note: Stock is decremented only once an order transitions to 'Paid' (see trigger below).
  v_order_id := 'PSA-' || nextval('public.order_num_seq');

  INSERT INTO public.orders (
    id, product_id, product_name, quantity, amount,
    customer_name, email, phone, address, pincode, payment_method, status
  ) VALUES (
    v_order_id, v_prod.id, v_prod.name, p_quantity, v_total,
    trim(p_customer_name), lower(trim(p_email)), v_clean_phone,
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

-- 3. Decrement stock only when an order transitions to Paid
CREATE OR REPLACE FUNCTION public.decrement_stock_on_paid()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF OLD.status = 'Pending' AND NEW.status = 'Paid' THEN
    UPDATE public.products
    SET stock = GREATEST(0, stock - NEW.quantity)
    WHERE id = NEW.product_id AND needs_shipping = true;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_decrement_stock_on_paid ON public.orders;
CREATE TRIGGER trg_decrement_stock_on_paid
  AFTER UPDATE OF status ON public.orders
  FOR EACH ROW
  EXECUTE FUNCTION public.decrement_stock_on_paid();

-- 4. Harden track_orders: require BOTH Order ID AND (email OR 10-digit phone)
DROP FUNCTION IF EXISTS public.track_orders(text);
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
  SELECT o.id, o.created_at, o.product_name, o.quantity, o.amount, o.payment_method, o.status
  FROM public.orders o
  WHERE lower(o.id) = lower(trim(coalesce(p_order_id, '')))
    AND (
      lower(o.email) = lower(trim(coalesce(p_contact, '')))
      OR (
        regexp_replace(coalesce(p_contact, ''), '\D', '', 'g') <> ''
        AND o.phone = regexp_replace(coalesce(p_contact, ''), '\D', '', 'g')
      )
    )
  ORDER BY o.created_at DESC
  LIMIT 1;
$$;

GRANT EXECUTE ON FUNCTION public.place_order(text, integer, text, text, text, text, text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.track_orders(text, text) TO anon, authenticated;
