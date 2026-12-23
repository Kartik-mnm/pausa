(function (window) {
  const SUPABASE_URL = 'https://nzsuughnhmhsfodjmato.supabase.co';
  const SUPABASE_PUBLISHABLE_KEY = 'sb_publishable_carIASfyHi3cqZlINFtPVw_Sin--KZc';

  const sb = window.supabase.createClient(SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY);

  function mapSettings(row) {
    const r = row || {};
    return {
      settings: {
        brandName: r.brand_name || 'Pausa',
        tagline: r.tagline || 'A guided journal for ten quiet minutes a day.',
        email: r.email || 'hello@pausajournal.in',
        phone: r.phone || '',
        heroVideo: r.hero_video || 'hero-bg.mp4',
        heroPoster: r.hero_poster || '',
        paymentNote: r.payment_note || 'After you place an order, we will contact you to confirm payment and delivery.',
        shippingCost: Number(r.shipping_cost) || 0,
        freeShippingThreshold: Number(r.free_shipping_threshold) || 0
      },
      hero: {
        badge: r.hero_badge || 'Soft copy and hardcopy now available',
        titleLine1: r.hero_title_line1 || 'Ten quiet minutes,',
        titleLine2: r.hero_title_line2 || 'every day.',
        subtitle: r.hero_subtitle || 'Pausa gives you a prompt, a page and a pause.',
        ctaPrimary: r.hero_cta_primary || 'Order now',
        ctaSecondary: r.hero_cta_secondary || "See what's inside"
      },
      stats: Array.isArray(r.stats) && r.stats.length ? r.stats : [
        { value: '90', unit: '', label: 'Daily prompts' },
        { value: '10', unit: 'min', label: 'A day is enough' },
        { value: '2', unit: '', label: 'Versions: soft copy or hardcopy' }
      ]
    };
  }

  function mapProduct(p) {
    return {
      id: p.id,
      name: p.name,
      price: Number(p.price) || 0,
      description: p.description || '',
      features: Array.isArray(p.features) ? p.features : [],
      recommended: Boolean(p.recommended),
      needsShipping: Boolean(p.needs_shipping),
      stock: Number(p.stock) || 0,
      sortOrder: Number(p.sort_order) || 0
    };
  }

  function mapOrder(o) {
    return {
      id: o.id,
      createdAt: o.created_at,
      productId: o.product_id,
      productName: o.product_name,
      quantity: Number(o.quantity) || 1,
      amount: Number(o.amount) || 0,
      customerName: o.customer_name || '',
      email: o.email || '',
      phone: o.phone || '',
      address: o.address || '',
      pincode: o.pincode || '',
      paymentMethod: o.payment_method || 'UPI',
      status: o.status || 'Pending'
    };
  }

  async function loadPublic() {
    // One failing table should not blank the whole landing page.
    const settled = await Promise.allSettled([
      sb.from('site_settings').select('*').eq('id', 1).maybeSingle(),
      sb.from('products').select('*').order('sort_order', { ascending: true }),
      sb.from('faqs').select('*').order('sort_order', { ascending: true }),
      sb.from('testimonials').select('*').order('sort_order', { ascending: true })
    ]);
    const pick = (result) => {
      if (result.status !== 'fulfilled' || result.value.error) return { data: null };
      return result.value;
    };
    const [settingsRes, productsRes, faqsRes, revsRes] = settled.map(pick);
    if (settled.every((r) => r.status !== 'fulfilled' || r.value.error)) {
      throw new Error('Could not load live store data');
    }

    const mapped = mapSettings(settingsRes.data);
    return {
      settings: mapped.settings,
      hero: mapped.hero,
      stats: mapped.stats,
      products: (productsRes.data || []).map(mapProduct),
      faqs: (faqsRes.data || []).map(f => ({ id: f.id, q: f.question, a: f.answer })),
      testimonials: (revsRes.data || []).map(t => ({ id: t.id, name: t.name, role: t.role, text: t.quote }))
    };
  }

  function normalizePhone(value) {
    let digits = String(value || '').replace(/\D/g, '');
    if (digits.length === 12 && digits.startsWith('91')) digits = digits.slice(2);
    if (digits.length === 11 && digits.startsWith('0')) digits = digits.slice(1);
    return digits;
  }

  function normalizeContact(value) {
    const raw = String(value || '').trim();
    if (raw.includes('@')) return raw.toLowerCase();
    const phone = normalizePhone(raw);
    return phone.length === 10 ? phone : raw;
  }

  async function placeOrder(input) {
    const { data, error } = await sb.rpc('place_order', {
      p_product_id: input.productId,
      p_quantity: Number(input.quantity) || 1,
      p_customer_name: input.customerName,
      p_email: input.email,
      p_phone: normalizePhone(input.phone),
      p_address: input.address || '',
      p_pincode: input.pincode || '',
      p_payment_method: input.paymentMethod || 'UPI'
    });
    if (error) throw error;
    const row = Array.isArray(data) ? data[0] : data;
    return mapOrder(row);
  }

  async function trackOrders(orderId, contact) {
    const { data, error } = await sb.rpc('track_orders', {
      p_order_id: String(orderId || '').trim(),
      p_contact: normalizeContact(contact)
    });
    if (error) throw error;
    return (data || []).map(mapOrder);
  }

  async function addSubscriber(email) {
    const clean = String(email || '').trim().toLowerCase();
    if (!/^\S+@\S+\.\S+$/.test(clean)) {
      return { ok: false, error: 'Please enter a valid email address.' };
    }
    const { error } = await sb.from('subscribers').insert({ email: clean });
    if (error) {
      if (error.code === '23505') return { ok: true, duplicate: true };
      return { ok: false, error: error.message || 'Could not save email.' };
    }
    return { ok: true, duplicate: false };
  }

  // Auth helpers
  async function getSession() {
    const { data } = await sb.auth.getSession();
    return data.session || null;
  }

  async function signIn(email, password) {
    const { data, error } = await sb.auth.signInWithPassword({ email, password });
    if (error) throw error;
    return data;
  }

  function onAuthChange(callback) {
    const { data } = sb.auth.onAuthStateChange((event) => callback(event));
    return data && data.subscription;
  }

  async function signOut() {
    await sb.auth.signOut();
  }

  async function isAdmin() {
    const session = await getSession();
    if (!session) return false;
    const { data, error } = await sb.from('admin_users').select('user_id').eq('user_id', session.user.id).maybeSingle();
    if (error) return false;
    return Boolean(data);
  }

  async function updatePassword(newPassword) {
    if (!newPassword || newPassword.length < 12) {
      throw new Error('Password must be at least 12 characters.');
    }
    const { error } = await sb.auth.updateUser({ password: newPassword });
    if (error) throw error;
  }

  // Admin CRUD
  async function loadAdminData() {
    const [pub, ordersRes, subsRes] = await Promise.all([
      loadPublic(),
      sb.from('orders').select('*').order('created_at', { ascending: false }),
      sb.from('subscribers').select('*').order('created_at', { ascending: false })
    ]);
    if (ordersRes.error) throw ordersRes.error;
    if (subsRes.error) throw subsRes.error;
    return {
      ...pub,
      orders: (ordersRes.data || []).map(mapOrder),
      subscribers: (subsRes.data || []).map(s => ({ id: s.id, email: s.email, createdAt: s.created_at }))
    };
  }

  async function updateOrderStatus(id, status) {
    const { error } = await sb.from('orders').update({ status }).eq('id', id);
    if (error) throw error;
  }

  async function deleteOrder(id) {
    const { error } = await sb.from('orders').delete().eq('id', id);
    if (error) throw error;
  }

  async function saveProducts(products) {
    for (let i = 0; i < products.length; i++) {
      const p = products[i];
      const { error } = await sb.from('products').update({
        name: p.name,
        price: Number(p.price) || 0,
        stock: Number(p.stock) || 0,
        description: p.description,
        features: p.features,
        recommended: Boolean(p.recommended),
        sort_order: i + 1
      }).eq('id', p.id);
      if (error) throw error;
    }
  }

  async function saveContent(hero, stats, settings) {
    const { error } = await sb.from('site_settings').update({
      brand_name: settings.brandName,
      tagline: settings.tagline,
      email: settings.email,
      phone: settings.phone,
      hero_video: settings.heroVideo,
      payment_note: settings.paymentNote,
      shipping_cost: Number(settings.shippingCost) || 0,
      free_shipping_threshold: Number(settings.freeShippingThreshold) || 0,
      hero_badge: hero.badge,
      hero_title_line1: hero.titleLine1,
      hero_title_line2: hero.titleLine2,
      hero_subtitle: hero.subtitle,
      hero_cta_primary: hero.ctaPrimary,
      hero_cta_secondary: hero.ctaSecondary,
      stats: stats,
      updated_at: new Date().toISOString()
    }).eq('id', 1);
    if (error) throw error;
  }

  async function saveFaqs(faqs) {
    const { data: existing, error: readErr } = await sb.from('faqs').select('id');
    if (readErr) throw readErr;
    const keepIds = new Set(faqs.map(f => f.id));
    const toDelete = (existing || []).map(r => r.id).filter(id => !keepIds.has(id));
    if (toDelete.length) {
      const { error } = await sb.from('faqs').delete().in('id', toDelete);
      if (error) throw error;
    }
    if (faqs.length) {
      const { error } = await sb.from('faqs').upsert(
        faqs.map((f, i) => ({ id: f.id, question: f.q, answer: f.a, sort_order: i + 1 }))
      );
      if (error) throw error;
    }
  }

  async function saveTestimonials(revs) {
    const { data: existing, error: readErr } = await sb.from('testimonials').select('id');
    if (readErr) throw readErr;
    const keepIds = new Set(revs.map(r => r.id));
    const toDelete = (existing || []).map(r => r.id).filter(id => !keepIds.has(id));
    if (toDelete.length) {
      const { error } = await sb.from('testimonials').delete().in('id', toDelete);
      if (error) throw error;
    }
    if (revs.length) {
      const { error } = await sb.from('testimonials').upsert(
        revs.map((r, i) => ({ id: r.id, name: r.name, role: r.role || '', quote: r.text, sort_order: i + 1 }))
      );
      if (error) throw error;
    }
  }

  async function deleteSubscriber(id) {
    const { error } = await sb.from('subscribers').delete().eq('id', id);
    if (error) throw error;
  }

  function formatINR(amount) {
    return '₹' + Number(amount || 0).toLocaleString('en-IN');
  }

  function escapeHtml(str) {
    return String(str == null ? '' : str)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  function formatDate(iso) {
    try {
      return new Date(iso).toLocaleDateString('en-IN', {
        day: 'numeric',
        month: 'short',
        year: 'numeric'
      });
    } catch (e) {
      return '';
    }
  }

  window.PausaStore = {
    SUPABASE_URL,
    client: sb,
    loadPublic,
    placeOrder,
    trackOrders,
    normalizePhone,
    normalizeContact,
    onAuthChange,
    addSubscriber,
    getSession,
    signIn,
    signOut,
    isAdmin,
    updatePassword,
    loadAdminData,
    updateOrderStatus,
    deleteOrder,
    saveProducts,
    saveContent,
    saveFaqs,
    saveTestimonials,
    deleteSubscriber,
    formatINR,
    escapeHtml,
    formatDate
  };
})(window);
