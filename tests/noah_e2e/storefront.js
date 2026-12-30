// Presentation only. Keep the real controls, their handlers and the server oracle.
async html => {
  const original = Array.from(document.querySelectorAll('article')).find(el =>
    el.querySelector('h3').textContent === 'Aurora Trail Backpack 65L');
  const cart = document.querySelector('#cart'), out = document.querySelector('#out');
  const order = document.querySelector('#order');
  document.body.innerHTML = html;
  const product = document.querySelector('#product'), receipt = document.querySelector('#receipt');
  product.querySelector('h1').textContent = original.querySelector('h3').textContent;
  product.append(original.querySelector('button'));
  product.after(cart);
  receipt.append(out);
  order.insertAdjacentHTML('beforebegin', '<div class="total">Order total <strong>$213.00</strong></div>');
  cart.querySelector('h2').textContent = 'Checkout';
  const count = document.querySelector('.count');
  new MutationObserver(() => {
    if (cart.hidden) return;
    product.hidden = true;
    count.textContent = '1';
  }).observe(cart, {attributes:true, attributeFilter:['hidden']});
  new MutationObserver(() => {
    if (!out.textContent.startsWith('Order placed')) return;
    cart.hidden = true;
    product.remove();
    receipt.hidden = false;
    count.textContent = '0';
  }).observe(out, {childList:true});
  const trees = document.querySelector('#treeline');
  for (let x = 0; x < 610; x += 9) {
    const height = 34 + 36 * Math.cos(x / 9) ** 2;
    const y = 423 + 25 * Math.sin(x / 84) - height;
    trees.insertAdjacentHTML('beforeend', `<path transform="translate(${x} ${y}) scale(${height/60})" fill="#183d36" d="M0 0l-8 24h4l-8 18h5l-9 21h32L7 42h5L4 24h4Z"/>`);
  }
  await document.images[0].decode();
  await document.fonts.ready;
}
