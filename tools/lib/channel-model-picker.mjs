/** Browser guard: confirmation must stay visible while the model list scrolls. */
export function inspectChannelModelPicker() {
  const dialog = document.querySelector('.channel-composer-model');
  const options = dialog?.querySelector('.channel-composer-model-options');
  const actions = dialog?.querySelector('.channel-composer-model-actions');
  if (!dialog || !options || !actions) throw new Error('Model picker did not load');
  const before = actions.getBoundingClientRect();
  const viewport = window.visualViewport;
  const viewportTop = viewport?.offsetTop ?? 0;
  const viewportBottom = viewportTop + (viewport?.height ?? window.innerHeight);
  const confirm = actions.querySelector('.channel-composer-model-done');
  const button = confirm?.getBoundingClientRect();
  const hit =
    button &&
    document.elementFromPoint(button.left + button.width / 2, button.top + button.height / 2);
  if (!confirm || !hit || !confirm.contains(hit)) {
    throw new Error('Model picker confirmation is covered by another surface');
  }
  const originalScroll = options.scrollTop;
  options.scrollTop = options.scrollHeight;
  const after = actions.getBoundingClientRect();
  options.scrollTop = originalScroll;
  if (
    getComputedStyle(dialog).overflowY !== 'hidden' ||
    before.top < viewportTop ||
    before.bottom > viewportBottom ||
    before.left < 0 ||
    before.right > window.innerWidth ||
    Math.abs(before.top - after.top) > 1
  ) {
    throw new Error(
      `Model picker confirmation is clipped or scrolls: ${JSON.stringify({
        top: before.top,
        bottom: before.bottom,
        afterTop: after.top,
        viewportHeight: window.innerHeight,
      })}`
    );
  }
  if (!options.querySelector('input[type="range"]')) {
    throw new Error('Model picker must reuse the thinking slider');
  }
  // One row let Antigravity spill into its neighbours. Allow more rows only
  // when every label and its default hint stay inside the same tap target.
  for (const choice of options.querySelectorAll('.config-picker__option')) {
    const box = choice.getBoundingClientRect();
    const hint = choice.querySelector('.config-picker__default-hint')?.getBoundingClientRect();
    if (choice.scrollWidth > choice.clientWidth + 1 || (hint && hint.bottom > box.bottom + 1)) {
      throw new Error(`Model picker label overflows its control: ${choice.textContent}`);
    }
    if (dialog.closest('[data-device="mobile"]') && box.height < 44) {
      throw new Error(`Model picker tap target too short: ${choice.textContent}`);
    }
  }
  return { visible: true, optionsScroll: options.scrollHeight > options.clientHeight };
}
