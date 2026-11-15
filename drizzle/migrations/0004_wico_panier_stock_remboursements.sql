CREATE TABLE IF NOT EXISTS public.order_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  produit_id uuid REFERENCES public.produits(id) ON DELETE SET NULL,
  titre text NOT NULL,
  unite text NOT NULL DEFAULT 'unité',
  quantite integer NOT NULL,
  prix_unitaire numeric NOT NULL,
  montant numeric NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT ON public.order_items TO authenticated;
GRANT ALL ON public.order_items TO service_role;
ALTER TABLE public.order_items ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Parties voient lignes" ON public.order_items;
CREATE POLICY "Parties voient lignes" ON public.order_items FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'admin') OR EXISTS (SELECT 1 FROM public.orders o WHERE o.id = order_id AND auth.uid() IN (o.acheteur_id, o.vendeur_id)));
REVOKE INSERT, UPDATE, DELETE ON public.order_items FROM authenticated, anon;
CREATE INDEX IF NOT EXISTS order_items_order_idx ON public.order_items (order_id, created_at);
CREATE INDEX IF NOT EXISTS order_items_produit_idx ON public.order_items (produit_id);

CREATE OR REPLACE FUNCTION public.order_items_calculer_ligne()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v public.produits%ROWTYPE;
  o public.orders%ROWTYPE;
  deja integer;
  reserve integer;
  disponible integer;
BEGIN
  IF NEW.produit_id IS NULL THEN RAISE EXCEPTION 'Ligne refusée : annonce obligatoire.'; END IF;
  IF NEW.quantite IS NULL OR NEW.quantite < 1 THEN RAISE EXCEPTION 'Ligne refusée : quantité invalide.'; END IF;
  SELECT * INTO v FROM public.produits WHERE id = NEW.produit_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Ligne refusée : annonce introuvable.'; END IF;
  IF v.publie IS DISTINCT FROM true THEN RAISE EXCEPTION 'Ligne refusée : annonce non publiée.'; END IF;
  IF NEW.quantite < v.quantite_min THEN RAISE EXCEPTION 'Ligne refusée : quantité minimale % %.', v.quantite_min, v.unite; END IF;
  SELECT * INTO o FROM public.orders WHERE id = NEW.order_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Ligne refusée : commande introuvable.'; END IF;
  IF o.acheteur_id = v.vendeur_id THEN RAISE EXCEPTION 'Ligne refusée : vous ne pouvez pas acheter votre propre annonce.'; END IF;
  IF o.vendeur_id IS DISTINCT FROM v.vendeur_id THEN RAISE EXCEPTION 'Ligne refusée : une commande ne concerne qu un seul vendeur.'; END IF;
  SELECT COALESCE(SUM(quantite), 0) INTO deja FROM public.order_items WHERE order_id = NEW.order_id AND produit_id = NEW.produit_id;
  SELECT COALESCE(SUM(oi.quantite), 0) INTO reserve FROM public.order_items oi JOIN public.orders cmd ON cmd.id = oi.order_id
   WHERE oi.produit_id = NEW.produit_id AND cmd.id <> NEW.order_id AND cmd.statut = 'en_attente_paiement' AND cmd.created_at > now() - interval '30 minutes';
  disponible := GREATEST(v.stock - reserve, 0);
  IF deja + NEW.quantite > disponible THEN RAISE EXCEPTION 'Ligne refusée : stock insuffisant (% % disponibles).', disponible, v.unite; END IF;
  NEW.titre := v.titre; NEW.unite := v.unite; NEW.prix_unitaire := v.prix; NEW.montant := round(v.prix * NEW.quantite, 7);
  RETURN NEW;
END; $$;
DROP TRIGGER IF EXISTS order_items_calculer_ligne ON public.order_items;
CREATE TRIGGER order_items_calculer_ligne BEFORE INSERT ON public.order_items FOR EACH ROW EXECUTE FUNCTION public.order_items_calculer_ligne();
REVOKE EXECUTE ON FUNCTION public.order_items_calculer_ligne() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.order_items_calculer_ligne() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.order_items_recalculer_order()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _order uuid; _n integer; _q integer; _m numeric; _ref public.order_items%ROWTYPE; _titre text; _unite text;
BEGIN
  IF TG_OP = 'DELETE' THEN _order := OLD.order_id; ELSE _order := NEW.order_id; END IF;
  SELECT COUNT(*), COALESCE(SUM(quantite), 0), COALESCE(SUM(montant), 0) INTO _n, _q, _m FROM public.order_items WHERE order_id = _order;
  IF _n = 0 THEN RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END; END IF;
  SELECT * INTO _ref FROM public.order_items WHERE order_id = _order ORDER BY created_at, id LIMIT 1;
  IF _n = 1 THEN _titre := _ref.titre; _unite := _ref.unite;
  ELSE _titre := _ref.titre || ' (+' || (_n - 1) || ' article' || CASE WHEN _n - 1 > 1 THEN 's' ELSE '' END || ')'; _unite := 'articles';
  END IF;
  UPDATE public.orders SET montant = round(_m, 7), quantite = _q, titre = _titre, unite = _unite WHERE id = _order;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END; $$;
DROP TRIGGER IF EXISTS order_items_recalculer_order ON public.order_items;
CREATE TRIGGER order_items_recalculer_order AFTER INSERT OR DELETE ON public.order_items FOR EACH ROW EXECUTE FUNCTION public.order_items_recalculer_order();
REVOKE EXECUTE ON FUNCTION public.order_items_recalculer_order() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.order_items_recalculer_order() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.orders_calculer_commande()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v public.produits%ROWTYPE;
BEGIN
  IF NEW.produit_id IS NOT NULL THEN
    SELECT * INTO v FROM public.produits WHERE id = NEW.produit_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Commande refusée : annonce introuvable.'; END IF;
    IF v.publie IS DISTINCT FROM true THEN RAISE EXCEPTION 'Commande refusée : annonce non publiée.'; END IF;
    IF NEW.quantite IS NULL OR NEW.quantite < 1 THEN RAISE EXCEPTION 'Commande refusée : quantité invalide.'; END IF;
    IF NEW.quantite < v.quantite_min THEN RAISE EXCEPTION 'Commande refusée : quantité minimale % %.', v.quantite_min, v.unite; END IF;
    IF NEW.quantite > v.stock THEN RAISE EXCEPTION 'Commande refusée : stock insuffisant (% % disponibles).', v.stock, v.unite; END IF;
    NEW.vendeur_id := v.vendeur_id; NEW.titre := v.titre; NEW.unite := v.unite; NEW.montant := round(v.prix * NEW.quantite, 7);
    IF NEW.acheteur_id = NEW.vendeur_id THEN RAISE EXCEPTION 'Commande refusée : vous ne pouvez pas acheter votre propre annonce.'; END IF;
    RETURN NEW;
  END IF;
  IF current_setting('wico.commande_multi', true) IS DISTINCT FROM 'on' THEN RAISE EXCEPTION 'Commande refusée : passez par la fonction creer_commandes().'; END IF;
  IF NEW.acheteur_id IS NULL THEN RAISE EXCEPTION 'Commande refusée : acheteur obligatoire.'; END IF;
  IF NEW.vendeur_id IS NULL OR NEW.vendeur_id = '00000000-0000-0000-0000-000000000000'::uuid THEN RAISE EXCEPTION 'Commande refusée : vendeur obligatoire.'; END IF;
  IF NEW.acheteur_id = NEW.vendeur_id THEN RAISE EXCEPTION 'Commande refusée : vous ne pouvez pas acheter votre propre annonce.'; END IF;
  IF NEW.statut IS DISTINCT FROM 'en_attente_paiement' THEN RAISE EXCEPTION 'Commande refusée : statut initial invalide.'; END IF;
  NEW.titre := ''; NEW.unite := 'articles'; NEW.quantite := 0; NEW.montant := 0;
  RETURN NEW;
END; $$;
DROP TRIGGER IF EXISTS orders_calculer_commande ON public.orders;
CREATE TRIGGER orders_calculer_commande BEFORE INSERT ON public.orders FOR EACH ROW EXECUTE FUNCTION public.orders_calculer_commande();
REVOKE EXECUTE ON FUNCTION public.orders_calculer_commande() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.orders_calculer_commande() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.orders_creer_ligne_unique()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.produit_id IS NULL THEN RETURN NULL; END IF;
  IF EXISTS (SELECT 1 FROM public.order_items WHERE order_id = NEW.id) THEN RETURN NULL; END IF;
  INSERT INTO public.order_items (order_id, produit_id, quantite) VALUES (NEW.id, NEW.produit_id, NEW.quantite);
  RETURN NULL;
END; $$;
DROP TRIGGER IF EXISTS orders_creer_ligne_unique ON public.orders;
CREATE TRIGGER orders_creer_ligne_unique AFTER INSERT ON public.orders FOR EACH ROW EXECUTE FUNCTION public.orders_creer_ligne_unique();
REVOKE EXECUTE ON FUNCTION public.orders_creer_ligne_unique() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.orders_creer_ligne_unique() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.creer_commandes(_lignes jsonb)
RETURNS SETOF public.orders LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  _acheteur uuid := auth.uid(); _vendeurs uuid[] := '{}'; _vidx integer; _v uuid; _n integer := 0;
  _rec jsonb; _pid uuid; _q integer; _p public.produits%ROWTYPE; _compte integer; _id uuid; _order public.orders;
BEGIN
  IF _acheteur IS NULL THEN RAISE EXCEPTION 'Connexion requise.'; END IF;
  IF _lignes IS NULL OR jsonb_typeof(_lignes) <> 'array' THEN RAISE EXCEPTION 'Panier invalide.'; END IF;
  _compte := jsonb_array_length(_lignes);
  IF _compte = 0 THEN RAISE EXCEPTION 'Panier vide.'; END IF;
  IF _compte > 50 THEN RAISE EXCEPTION 'Trop d articles dans le panier.'; END IF;
  PERFORM set_config('wico.commande_multi', 'on', true);
  FOR _rec IN SELECT elem FROM jsonb_array_elements(_lignes) AS t(elem) LOOP
    BEGIN
      _pid := (_rec ->> 'produit_id')::uuid; _q := (_rec ->> 'quantite')::integer;
    EXCEPTION WHEN others THEN RAISE EXCEPTION 'Panier invalide : article mal formé.';
    END;
    IF _pid IS NULL OR _q IS NULL OR _q < 1 THEN RAISE EXCEPTION 'Panier invalide : article ou quantité manquant.'; END IF;
    SELECT * INTO _p FROM public.produits WHERE id = _pid;
    IF NOT FOUND THEN RAISE EXCEPTION 'Annonce introuvable.'; END IF;
    IF _p.publie IS DISTINCT FROM true THEN RAISE EXCEPTION 'Annonce retirée du marché : %.', _p.titre; END IF;
    IF _p.vendeur_id = _acheteur THEN RAISE EXCEPTION 'Vente impossible : c est votre annonce.'; END IF;
    _vidx := array_position(_vendeurs, _p.vendeur_id);
    IF _vidx IS NULL THEN _vendeurs := _vendeurs || _p.vendeur_id; END IF;
    _n := _n + 1;
    IF _n > 200 THEN RAISE EXCEPTION 'Trop d articles dans le panier.'; END IF;
  END LOOP;
  FOREACH _v IN ARRAY _vendeurs LOOP
    INSERT INTO public.orders (acheteur_id, vendeur_id, titre, unite, quantite, montant, statut)
    VALUES (_acheteur, _v, '', 'articles', 0, 0, 'en_attente_paiement') RETURNING id INTO _id;
    INSERT INTO public.order_items (order_id, produit_id, quantite)
    SELECT _id, (elem ->> 'produit_id')::uuid, SUM((elem ->> 'quantite')::integer)::integer
      FROM jsonb_array_elements(_lignes) AS t(elem)
      JOIN public.produits p ON p.id = (elem ->> 'produit_id')::uuid
     WHERE p.vendeur_id = _v GROUP BY 2;
    SELECT * INTO _order FROM public.orders WHERE id = _id;
    IF _order.montant IS NULL OR _order.montant <= 0 THEN RAISE EXCEPTION 'Commande refusée : montant invalide.'; END IF;
    RETURN NEXT _order;
  END LOOP;
  RETURN;
END; $$;
REVOKE ALL ON FUNCTION public.creer_commandes(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.creer_commandes(jsonb) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.decrementer_stock(_produit uuid, _qte integer)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _maj integer;
BEGIN
  IF _produit IS NULL THEN RAISE EXCEPTION 'Produit obligatoire.'; END IF;
  IF _qte IS NULL OR _qte < 1 THEN RAISE EXCEPTION 'Quantité invalide.'; END IF;
  UPDATE public.produits SET stock = stock - _qte WHERE id = _produit AND stock >= _qte;
  GET DIAGNOSTICS _maj = ROW_COUNT;
  RETURN _maj = 1;
END; $$;
REVOKE ALL ON FUNCTION public.decrementer_stock(uuid, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.decrementer_stock(uuid, integer) TO service_role;

ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS paid_held_at timestamptz;
UPDATE public.payments SET paid_held_at = updated_at WHERE statut = 'paid_held' AND paid_held_at IS NULL;

ALTER TABLE public.payments
  ADD COLUMN IF NOT EXISTS a_rembourser boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS rembourse_le timestamptz,
  ADD COLUMN IF NOT EXISTS rembourse_par uuid;
CREATE INDEX IF NOT EXISTS payments_a_rembourser_idx ON public.payments (a_rembourser, created_at DESC) WHERE a_rembourser = true AND statut <> 'refunded';