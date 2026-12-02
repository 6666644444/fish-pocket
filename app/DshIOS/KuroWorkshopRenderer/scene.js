/* Native callers pass JSON strings and key labels through WebKit arguments. */
(() => {
  const context = document.querySelector('canvas').getContext('2d');
  const renderer = KuroRenderer;
  const classic = { formatVersion: 1, name: 'KuroCat', palette: { body: '#161618', whiskers: '#E0E6EBAD', crease: '#D1EBE3C2' }, idleLegs: 'chest' };
  const keys = new Map(renderer.KEYCAPS.map(cap => [cap.legend === 'space' ? 'SPACE' : cap.legend, cap]));
  const workKeys = ['F', 'J', 'D', 'K'].map(label => keys.get(label));
  let skin, state, theme, lastTime = 0, motionStart = 0, activity = 'resting';
  let running = false, frame = 0, queue = [], nextKey = 0, loadRevision = 0;
  let drag = null, hopStart = null, hopEnd = 0;
  let leftTapUntil = 0, rightTapUntil = 0;
  let nextWorkTap = 0, workKeyIndex = 0;
  let lastKey = null, velocity = {};
  const hopTakeoff = 0.16, hopLanding = 0.58, hopDuration = 0.83;
  const typingLookDuration = 650, typingLeanDuration = 140;

  function spring(field, target, dt, stiffness, damping) {
    // Substep after a slow frame so the desktop spring remains stable at high stiffness.
    const steps = Math.max(1, Math.ceil(dt * 60));
    for (let i = 0; i < steps; i++) {
      [state[field], velocity[field]] = renderer.stepSpring(
        state[field], velocity[field] || 0, target, dt / steps, stiffness, damping
      );
    }
  }

  function updateLook(now, dt, elapsed, thinking, yawn, playLift) {
    const age = lastKey ? now - lastKey.time : Infinity;
    const key = !drag && age < typingLookDuration ? lastKey.point : null;
    const typing = key && age < typingLeanDuration;
    const coding = !drag && activity === 'coding';
    const seatX = renderer.SEAT_ANCHOR.x;
    // The desktop averages the typing paw with the other paw at the seat origin.
    const lean = typing ? (key.x - seatX) * 0.5 : 0;
    spring('bodyShiftX', lean * 0.14, dt, 140, 18);
    spring('bodyTilt', lean * 0.0011, dt, 140, 18);
    const workNod = coding && !key ? 1.5 + 1.5 * Math.sin(elapsed * 10) : 0;
    spring('headOffsetY', playLift + (typing ? 3.5 : workNod), dt, 180, 19);

    const yaw = key ? Math.max(-0.85, Math.min(0.85, (key.x - seatX - state.bodyShiftX) / 95))
      : drag ? 0 : activity === 'waiting' ? 0.2
        : activity === 'searching' ? Math.sin(elapsed * 5) * 0.4 : 0;
    const pitch = key ? Math.max(-0.3, Math.min(0.92, (key.y - 124 - state.headOffsetY) / 125))
      : coding ? 0.38 : thinking ? -0.62 : yawn ? -0.28 : 0;
    spring('headYaw', yaw, dt, 88, 14.5);
    spring('headPitch', pitch, dt, 88, 14.5);
    const tilt = key ? lean * 0.0011 * 0.45 + state.headYaw * (0.11 - 0.04 * state.headPitch)
      : thinking ? 0.12 + 0.035 * Math.sin(elapsed * 2.4) : 0;
    spring('headTilt', tilt, dt, 130, 16);
    spring('eyeGazeX', key ? yaw * 0.88 : thinking ? 0.48 + 0.14 * Math.sin(elapsed * 2.1) : yaw, dt, 210, 21);
    spring('eyeGazeY', key || coding ? pitch * 0.85 : thinking ? -0.76 : 0, dt, 210, 21);
  }

  function ease(value) {
    const t = Math.max(0, Math.min(1, value));
    return t * t * (3 - 2 * t);
  }

  function pulse(time, start, peak, end) {
    return ease((time - start) / (peak - start)) * (1 - ease((time - peak) / (end - peak)));
  }

  function updateHop(now, dt) {
    const elapsed = hopStart === null ? Infinity : (now - hopStart) / 1000;
    const second = elapsed >= hopDuration;
    const time = elapsed - (second ? hopDuration : 0);
    const jumping = !drag && elapsed < hopEnd;
    const flight = (time - hopTakeoff) / (hopLanding - hopTakeoff);
    state.celebrationLift = jumping && flight > 0 && flight < 1
      ? (second ? 21 : 30) * 4 * flight * (1 - flight) : 0;

    const crouch = jumping ? pulse(time, 0, 0.10, hopTakeoff) : 0;
    const landing = jumping ? pulse(time, hopLanding, 0.66, hopDuration) : 0;
    const stretch = jumping ? pulse(time, 0.11, 0.22, 0.39) : 0;
    const firstPaw = jumping ? pulse(time, 0.12, 0.33, hopLanding) : 0;
    const secondPaw = jumping ? pulse(time, 0.16, 0.39, 0.63) : 0;
    const tail = jumping ? pulse(time, 0.18, 0.45, 0.64) : 0;
    const settle = 1 - Math.exp(-dt * 24);
    const squash = 1 - (0.13 * crouch + 0.16 * landing - 0.09 * stretch) * (second ? 0.75 : 1);
    state.bodySquash += (squash - state.bodySquash) * settle;
    state.hopLeftPaw += ((second ? secondPaw : firstPaw) - state.hopLeftPaw) * settle;
    state.hopRightPaw += ((second ? firstPaw : secondPaw) - state.hopRightPaw) * settle;
    state.hopTail += (tail - state.hopTail) * settle;
    const headDip = jumping ? 4 * crouch - 3 * stretch + 5 * pulse(time, 0.55, 0.70, hopDuration) : 0;
    state.hopHead += (headDip - state.hopHead) * settle;
    if (!jumping) hopStart = null;
  }

  function releasePaw(paw, rest, dt) {
    const decay = Math.exp(-dt * 21);
    paw.x = rest.x + (paw.x - rest.x) * decay;
    paw.y = rest.y + (paw.y - rest.y) * decay;
    return Math.hypot(paw.x - rest.x, paw.y - rest.y) > 0.75;
  }

  function tapKey(cap, now, showInputFeedback) {
    const leftPaw = state.leftPaw, rightPaw = state.rightPaw;
    renderer.triggerKeyTap(state, skin, cap, showInputFeedback);
    if (state.leftPaw !== leftPaw) leftTapUntil = now + 65;
    if (state.rightPaw !== rightPaw) rightTapUntil = now + 65;
  }

  function draw() {
    renderer.drawScene(context, skin, state, { kbTheme: theme, whiteOutline: true });
  }

  function animate(now) {
    if (!running || !skin) return;
    const dt = Math.min(0.05, (now - (lastTime || now)) / 1000);
    lastTime = now;
    state.time += dt;
    const standby = activity === 'standby' && !drag;
    if (!drag && now >= nextKey && queue.length) {
      tapKey(queue.shift(), now, true);
      nextKey = now + 85;
    } else if (!drag && activity === 'coding' && !queue.length && now >= nextWorkTap &&
               (!lastKey || now - lastKey.time >= typingLookDuration)) {
      tapKey(workKeys[workKeyIndex], now, false);
      workKeyIndex = (workKeyIndex + 1) % workKeys.length;
      nextWorkTap = now + 280;
    }
    if (state.leftPawActive && now >= leftTapUntil) {
      state.leftPawActive = releasePaw(state.leftPaw, renderer.LEFT_PAW_REST, dt);
    }
    if (state.rightPawActive && now >= rightTapUntil) {
      state.rightPawActive = releasePaw(state.rightPaw, renderer.RIGHT_PAW_REST, dt);
    }
    const feedbackFade = Math.exp(-dt * 8);
    for (const key of Object.keys(state.keyGlow)) {
      state.keyGlow[key] *= feedbackFade;
      if (state.keyGlow[key] < 0.01) delete state.keyGlow[key];
    }
    state.earTwitch *= feedbackFade;
    state.tailPhase += dt * 1.55;
    const elapsed = (now - motionStart) / 1000;
    const thinking = activity === 'thinking' && !drag;
    const yawn = standby && elapsed < 1;
    const sleeping = standby && elapsed >= 1.5;
    const blink = pulse(state.time % 4, 2.93, 3.00, 3.13);
    const lids = sleeping ? 1 : Math.max(blink, state.yawnAmount * 0.55);
    state.sleepiness += ((sleeping ? 1 : 0) - state.sleepiness) * (1 - Math.exp(-dt * 5));
    state.blinkProgress += (lids - state.blinkProgress) * (1 - Math.exp(-dt * 18));
    const playTime = (elapsed % 1.2) / 0.85;
    const playLift = activity === 'playing' && !drag && playTime < 1 ? -16 * Math.sin(Math.PI * playTime) : 0;
    updateLook(now, dt, elapsed, thinking, yawn, playLift);
    updateHop(now, dt);
    const damping = Math.exp(-dt * 8);
    state.dragSwingTarget *= damping;
    state.dragSwingYTarget *= damping;
    renderer.stepPhysicsExtras(state, skin, drag ? 'drag' : sleeping ? 'sleep' : yawn ? 'yawn' : 'idle', dt, false);
    draw();
    frame = requestAnimationFrame(animate);
  }

  window.configurePet = async (skinJSON, keyboardJSON) => {
    const revision = ++loadRevision;
    cancelAnimationFrame(frame);
    const raw = skinJSON ? JSON.parse(skinJSON) : classic;
    if (['beagle', 'damiao', 'naimi'].includes(raw.renderStyle)) return 'artwork';
    if (!KuroSpec.validateRawSkin(raw).ok) return 'invalid';
    if ((raw.decorations || []).some(deco => !/^(?:data:image\/png;base64,)?[A-Za-z0-9+/=]+$/.test(deco.png))) return 'invalid';
    const resolved = KuroSpec.resolveSkin(raw);
    await renderer.preloadDecorations(resolved.decorations);
    if (revision !== loadRevision) return 'invalid';
    skin = resolved;
    theme = 'classicMilk';
    if (keyboardJSON) {
      theme = 'pocketWorkshop';
      renderer.registerKeyboardTheme(theme, JSON.parse(keyboardJSON).colors);
    }
    state = renderer.createDefaultState();
    lastKey = null;
    velocity = {};
    drag = null;
    activity = 'resting';
    hopStart = null;
    queue = [];
    nextKey = leftTapUntil = rightTapUntil = 0;
    nextWorkTap = workKeyIndex = 0;
    lastTime = 0;
    motionStart = performance.now();
    draw();
    if (running) frame = requestAnimationFrame(animate);
    return 'ok';
  };

  window.updatePet = (newActivity, keyLabels, animatePet, dragPosition = null) => {
    if (!skin) return;
    if (dragPosition) {
      if (drag) {
        if (drag.x !== dragPosition.x) {
          state.dragSwingTarget = Math.max(-0.92, Math.min(0.92, (drag.x - dragPosition.x) * 5));
        }
        if (drag.y !== dragPosition.y) {
          state.dragSwingYTarget = Math.max(-0.78, Math.min(0.78, (drag.y - dragPosition.y) * 4));
        }
      } else {
        queue = [];
        state.dragSwingTarget = 0;
        state.dragSwingYTarget = 0;
        state.scruffDrag = 1;
      }
    }
    drag = dragPosition;
    const now = performance.now();
    if (newActivity !== activity) {
      if (activity === 'standby') state.sleepiness = 0;
      if (newActivity === 'celebrating' && animatePet && !drag) {
        if (hopStart === null || (now - hopStart) / 1000 >= hopEnd) {
          hopStart = now;
          hopEnd = 2 * hopDuration;
        }
      } else if (hopStart !== null) {
        const elapsed = (now - hopStart) / 1000;
        // Finish the airborne part and absorb the landing. Skip any unstarted jump.
        const start = elapsed >= hopDuration ? hopDuration : 0;
        hopEnd = elapsed < start + hopTakeoff ? elapsed : Math.min(hopEnd, start + hopDuration);
      }
      activity = newActivity;
      motionStart = now;
      nextWorkTap = now;
      workKeyIndex = 0;
    }
    if (drag) lastKey = null;
    if (animatePet && !drag) {
      const typed = keyLabels.map(label => keys.get(label)).filter(Boolean);
      if (typed.length) {
        const cap = typed[typed.length - 1];
        // Gaze follows the newest key immediately, independent of the paw animation queue.
        lastKey = { point: renderer.keycapPoint(cap), time: now };
        queue = queue.concat(typed).slice(-64);
      }
    }
    if (animatePet) {
      if (!running) {
        lastTime = 0;
        motionStart = now;
        frame = requestAnimationFrame(animate);
      }
      if (drag && !state.isScruffDragging) {
        hopStart = null;
        state.celebrationLift = 0;
        renderer.stepPhysicsExtras(state, skin, 'drag', 0.001);
        draw();
      }
    } else {
      cancelAnimationFrame(frame);
      queue = [];
      hopStart = null;
      state = renderer.createDefaultState();
      lastKey = null;
      velocity = {};
      if (drag) {
        state.scruffDrag = 1;
        renderer.stepPhysicsExtras(state, skin, 'drag', 0.001);
      } else if (activity === 'waiting') {
        state.headYaw = state.eyeGazeX = 0.2;
      }
      draw();
    }
    running = animatePet;
  };

  // Render a list thumbnail without touching the state of the animated pet.
  window.workshopThumbnail = async (skinJSON, keyboardJSON, keyboardOnly) => {
    const canvas = document.createElement('canvas');
    canvas.width = 320;
    canvas.height = keyboardOnly ? 168 : 284;
    const ctx = canvas.getContext('2d');
    if (keyboardOnly) {
      renderer.drawKeyboardCardPreview(ctx, JSON.parse(keyboardJSON).colors);
    } else {
      const raw = JSON.parse(skinJSON);
      if (!KuroSpec.validateRawSkin(raw).ok) return null;
      if (['beagle', 'damiao', 'naimi'].includes(raw.renderStyle)) return null;
      if ((raw.decorations || []).some(deco => !/^(?:data:image\/png;base64,)?[A-Za-z0-9+/=]+$/.test(deco.png))) return null;
      const resolved = KuroSpec.resolveSkin(raw);
      await renderer.preloadDecorations(resolved.decorations);
      const themeID = keyboardJSON ? 'pocketListPreview' : 'classicMilk';
      if (keyboardJSON) renderer.registerKeyboardTheme(themeID, JSON.parse(keyboardJSON).colors);
      const preview = renderer.renderPreviewBase64(resolved, themeID);
      return preview;
    }
    return canvas.toDataURL('image/png').split(',')[1];
  };

  window.petThumbnail = () => context.canvas.toDataURL('image/png').split(',')[1];
})();
