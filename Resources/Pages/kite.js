// Kite internal pages: bridge shim + shared UI helpers. Loaded in <head> by every page.
'use strict';
window.kite = {
  call: (cmd, args) => {
    const handler = window.webkit && webkit.messageHandlers && webkit.messageHandlers.kite;
    return handler ? handler.postMessage({ cmd, args: args || {} }) : Promise.reject(new Error('no bridge'));
  },
};

// Icon sprite (Leo icons, MPL-2.0 — see NOTICE.md).
(() => {
  const P = {
    search: 'M10.498 2a8.498 8.498 0 1 0 5.843 14.67l4.292 4.291a.8.8 0 1 0 1.131-1.13l-4.367-4.368A8.498 8.498 0 0 0 10.499 2M3.6 10.498a6.898 6.898 0 1 1 13.797 0 6.898 6.898 0 0 1-13.797 0',
    more: 'M12 8c1.1 0 2-.9 2-2s-.9-2-2-2-2 .9-2 2 .9 2 2 2m0 2c-1.1 0-2 .9-2 2s.9 2 2 2 2-.9 2-2-.9-2-2-2m0 6c-1.1 0-2 .9-2 2s.9 2 2 2 2-.9 2-2-.9-2-2-2',
    close: 'M5.287 5.287a.85.85 0 0 0 0 1.202L10.797 12l-5.51 5.511a.85.85 0 0 0 1.202 1.202L12 13.203l5.51 5.51a.85.85 0 0 0 1.202-1.203L13.202 12l5.51-5.51a.85.85 0 0 0-1.202-1.202L12 10.798 6.489 5.287a.85.85 0 0 0-1.202 0',
    folder: 'M20.333 20.667H3.667C2.747 20.667 2 19.919 2 19V5.667A1.67 1.67 0 0 1 3.667 4H9.5c.026 0 .047.013.072.015a.8.8 0 0 1 .32.097c.023.012.048.014.07.028l2.335 1.557h8.036c.92 0 1.667.717 1.667 1.636V19c0 .92-.747 1.667-1.667 1.667m0-13.333H12a.8.8 0 0 1-.288-.058q-.043-.018-.084-.04c-.03-.015-.061-.023-.09-.043l-2.29-1.526H3.667v13.447h16.666z',
    download: 'M12 2.5c.428 0 .775.347.775.776V14.49l3.039-3.038a.776.776 0 0 1 1.097 1.096l-4.363 4.363a.776.776 0 0 1-1.096 0l-4.363-4.363a.776.776 0 0 1 1.097-1.096l3.039 3.038V3.276c0-.429.347-.776.775-.776M3.276 15.587c.428 0 .775.347.775.775v2.181c0 .777.63 1.406 1.406 1.406h13.086c.777 0 1.406-.63 1.406-1.406v-2.18a.775.775 0 1 1 1.551 0v2.18a2.957 2.957 0 0 1-2.957 2.957H5.457A2.957 2.957 0 0 1 2.5 18.543v-2.18c0-.43.347-.776.776-.776',
    right: 'M15.316 11.434a.8.8 0 0 1 0 1.132l-5.5 5.5a.8.8 0 1 1-1.132-1.132L13.62 12 8.684 7.066a.8.8 0 1 1 1.132-1.132z',
    down: 'M12.566 15.316a.8.8 0 0 1-1.132 0l-5.5-5.5a.8.8 0 1 1 1.132-1.132L12 13.62l4.934-4.935a.8.8 0 1 1 1.132 1.132z',
    link: 'M13.434 4.434a4.336 4.336 0 0 1 6.132 6.132l-3.998 3.997a4.3 4.3 0 0 1-6.14-.003.8.8 0 0 1 1.143-1.12 2.7 2.7 0 0 0 3.858 0l.005-.006 4-4a2.736 2.736 0 0 0-3.868-3.868l-.5.5a.8.8 0 0 1-1.132-1.132zm-3.6 4.051a4.3 4.3 0 0 1 4.737.955.8.8 0 1 1-1.142 1.12 2.7 2.7 0 0 0-3.858 0l-.005.006-4 4a2.735 2.735 0 1 0 3.868 3.868l.5-.5a.8.8 0 0 1 1.132 1.132l-.5.5a4.336 4.336 0 0 1-6.132-6.132l3.997-3.997a4.3 4.3 0 0 1 1.403-.952',
    launch: 'M15.429 3h4.8a.77.77 0 0 1 .771.771v4.8a.771.771 0 0 1-1.543 0V5.634L8.431 16.66a.772.772 0 0 1-1.09-1.091L18.365 4.543H15.43a.771.771 0 1 1 0-1.543m-9.6 4.286c-.71 0-1.286.575-1.286 1.285v9.6c0 .71.575 1.286 1.286 1.286h9.6c.71 0 1.285-.576 1.285-1.286V10.63a.771.771 0 1 1 1.543 0v7.542A2.83 2.83 0 0 1 15.43 21h-9.6A2.83 2.83 0 0 1 3 18.171v-9.6a2.83 2.83 0 0 1 2.829-2.828h7.542a.771.771 0 1 1 0 1.543z',
    rocket: 'M16.717 7.622a2.906 2.906 0 1 1-4.11 4.11 2.906 2.906 0 0 1 4.11-4.11m-1.12 2.989a1.321 1.321 0 1 0-1.869-1.869 1.321 1.321 0 0 0 1.868 1.868M19.738 3.01a1.427 1.427 0 0 1 1.59 1.59l-.542 4.413a7.13 7.13 0 0 1-3.77 5.45l-1.246.652c.42 2.56-.666 4.304-1.84 5.371a7.6 7.6 0 0 1-2.406 1.465l-.016.005-.005.002h-.002s-.002.001-.252-.75l.25.751a.792.792 0 0 1-1.027-.596l-.708-3.539a.8.8 0 0 1-.145-.115l-2.82-2.82-3.5-.7a.793.793 0 0 1-.597-1.027v-.002l.001-.002.002-.005.005-.015a3 3 0 0 1 .083-.217 7.6 7.6 0 0 1 1.382-2.19c1.002-1.102 2.6-2.127 4.911-1.9l.79-1.508a7.13 7.13 0 0 1 5.45-3.77zm-.008 1.6-4.21.517a5.55 5.55 0 0 0-4.24 2.932l-3.117 5.954 2.164 2.164 5.954-3.118a5.55 5.55 0 0 0 2.932-4.238zm-8.424 12.844 2.96-1.55c.103 1.61-.609 2.69-1.402 3.41-.351.32-.718.566-1.036.749zM8.271 10.39c-1.344.053-2.277.698-2.923 1.408-.32.351-.566.718-.748 1.037l2.164.432zM3.45 20.388l-.002-.004-.003-.01-.009-.029-.028-.096a5.6 5.6 0 0 1-.186-1.417c0-.87.219-2.04 1.167-2.989a.793.793 0 0 1 1.12 1.121c-.545.546-.701 1.243-.701 1.868a4 4 0 0 0 .054.648c.18.03.402.054.648.054.625 0 1.322-.156 1.868-.702a.793.793 0 0 1 1.12 1.12c-.947.95-2.119 1.167-2.988 1.167a5.6 5.6 0 0 1-1.513-.213l-.03-.01-.009-.002-.004-.002h-.002a.8.8 0 0 1-.502-.502',
    appearance: 'M15.166 17c-1.016 0-1.214.207-1.216.21-.067.156.146.774.26 1.107.284.827.638 1.856.033 2.704-.626.877-1.929.979-2.855.979C5.948 22 2 17.794 2 12 2 6.486 6.486 2 12 2s10 4.486 10 10c0 1.857-1.44 5-6.834 5M12 3.667c-4.595 0-8.333 3.738-8.333 8.333 0 4.83 3.246 8.333 7.721 8.333 1.284 0 1.497-.278 1.499-.28.106-.15-.137-.855-.253-1.194-.277-.804-.62-1.804-.04-2.617.58-.815 1.746-.909 2.572-.909 4.079 0 5.167-2.095 5.167-3.333 0-4.595-3.738-8.333-8.333-8.333m5 9.166a1.667 1.667 0 1 1 .001-3.334A1.667 1.667 0 0 1 17 12.833m-3.333-4.166a1.667 1.667 0 1 1 0-3.335 1.667 1.667 0 0 1 0 3.335m-4.999 1.666A1.667 1.667 0 1 1 8.666 7a1.667 1.667 0 0 1 .002 3.334m.832 3.334a1.667 1.667 0 1 1-3.334 0 1.667 1.667 0 0 1 3.334 0',
    shield: 'M11.915 3.62 5.497 6.473a.23.23 0 0 0-.14.214v4.31c0 4.275 2.885 8.22 6.653 9.346 3.769-1.125 6.653-5.07 6.653-9.346v-4.31a.23.23 0 0 0-.14-.214L12.106 3.62a.23.23 0 0 0-.19 0m-.65-1.462a1.83 1.83 0 0 1 1.49 0l6.419 2.853a1.83 1.83 0 0 1 1.089 1.676v4.31c0 5.089-3.521 9.848-8.253 11.003-4.731-1.155-8.252-5.914-8.252-11.003v-4.31c0-.725.426-1.382 1.089-1.676zm1.057 12.831a.833.833 0 0 1-1.205.145l-2.984-2.502a.832.832 0 1 1 1.07-1.278l2.304 1.93 3.157-4.287a.833.833 0 1 1 1.342.989z',
    lock: 'M17.833 22H6.167c-1.379 0-2.5-1.12-2.5-2.5v-8.333c0-1.379 1.121-2.5 2.5-2.5H7V7c0-2.757 2.242-5 5-5s5 2.243 5 5v1.667h.833c1.379 0 2.5 1.121 2.5 2.5V19.5c0 1.38-1.121 2.5-2.5 2.5M12 3.667A3.337 3.337 0 0 0 8.667 7v1.667h6.666V7A3.337 3.337 0 0 0 12 3.667m6.667 7.5a.834.834 0 0 0-.834-.834H6.167a.834.834 0 0 0-.834.834V19.5c0 .46.374.833.834.833h11.666c.46 0 .834-.374.834-.833zm-5.834 4.35v1.9a.833.833 0 1 1-1.666 0v-1.9a1.66 1.66 0 0 1-.834-1.434 1.668 1.668 0 0 1 3.334 0c0 .614-.338 1.145-.834 1.435',
    speed: 'M10.007 10.174a.83.83 0 0 1 1.179 0l1.888 1.888c.137-.036.278-.062.426-.062.92 0 1.667.748 1.667 1.667s-.748 1.666-1.667 1.666a1.67 1.67 0 0 1-1.667-1.666c0-.149.026-.29.063-.427l-1.889-1.888a.833.833 0 0 1 0-1.178M21.59 7.59l-1.285 1.285a8.3 8.3 0 0 1 1.53 4.793c0 4.595-3.74 8.333-8.334 8.333a8.35 8.35 0 0 1-6.21-2.777.833.833 0 1 1 1.242-1.111 6.68 6.68 0 0 0 4.968 2.221 6.674 6.674 0 0 0 6.666-6.666A6.674 6.674 0 0 0 13.5 7a6.66 6.66 0 0 0-5.068 2.336.833.833 0 1 1-1.266-1.083 8.32 8.32 0 0 1 5.501-2.875V3.667h-.834a.833.833 0 0 1 0-1.667h3.334a.833.833 0 1 1 0 1.667h-.833v1.709a8.3 8.3 0 0 1 3.958 1.487l1.286-1.286a.83.83 0 0 1 1.178 0l.833.834a.833.833 0 0 1 0 1.178M6.001 12H1.833a.834.834 0 1 1 0-1.667H6A.833.833 0 0 1 6 12m-2.501.833h5a.833.833 0 0 1 0 1.667h-5a.833.833 0 0 1 0-1.667m.834 2.5h2.5a.833.833 0 1 1 0 1.667h-2.5a.834.834 0 1 1 0-1.667',
    info: 'M12 2c5.523 0 10 4.477 10 10s-4.477 10-10 10S2 17.523 2 12 6.477 2 12 2m0 1.538a8.462 8.462 0 1 0 0 16.924 8.462 8.462 0 0 0 0-16.924m0 6.924a.77.77 0 0 1 .77.768v4.847a.769.769 0 0 1-1.54 0V11.23a.77.77 0 0 1 .77-.768M12 7a1.1 1.1 0 1 1 0 2.2A1.1 1.1 0 0 1 12 7',
    glasses: 'M6 9.6a4 4 0 1 0 0 8 4 4 0 0 0 0-8m0 1.6a2.4 2.4 0 1 1 0 4.8 2.4 2.4 0 0 1 0-4.8M18 9.6a4 4 0 1 0 0 8 4 4 0 0 0 0-8m0 1.6a2.4 2.4 0 1 1 0 4.8 2.4 2.4 0 0 1 0-4.8M9.6 12.2a3.4 3.4 0 0 1 4.8 0l-1.13 1.13a1.8 1.8 0 0 0-2.54 0z',
    file: 'M5.957 3.517a.31.31 0 0 0-.308.308v16.35c0 .17.138.308.308.308h12.086c.17 0 .308-.137.308-.308v-8.53a2.44 2.44 0 0 0-2.441-2.441h-1.422a1.825 1.825 0 0 1-1.824-1.825V5.957a2.44 2.44 0 0 0-2.441-2.44zm0-1.517a1.825 1.825 0 0 0-1.824 1.825v16.35c0 1.008.817 1.825 1.824 1.825h12.086a1.825 1.825 0 0 0 1.824-1.825V11.29A9.29 9.29 0 0 0 10.578 2zm7.812 2.2a3.94 3.94 0 0 1 .411 1.757V7.38c0 .17.138.308.308.308h1.422a3.94 3.94 0 0 1 1.758.41A7.8 7.8 0 0 0 13.769 4.2',
  };
  // File-type glyphs drawn on top of the plain file outline.
  const F = {
    image: 'M9.254 15.032a.83.83 0 0 1 1.127-.193l.622.415 1.577-1.918a.833.833 0 0 1 1.346.084l2.107 3.333a.834.834 0 0 1-.704 1.279H8.67a.834.834 0 0 1-.665-1.334zm.667-2a1.25 1.25 0 1 1 0-2.5 1.25 1.25 0 0 1 0 2.5',
    text: 'M8.5 12.2h7a.8.8 0 0 1 0 1.6h-7a.8.8 0 0 1 0-1.6m0 3.2h7a.8.8 0 0 1 0 1.6h-7a.8.8 0 0 1 0-1.6',
    video: 'M8.835 11.88a1.41 1.41 0 0 1 2.11-1.223l3.85 2.2a1.41 1.41 0 0 1 0 2.448l-3.85 2.2a1.41 1.41 0 0 1-2.11-1.224zm1.6.329v3.744l3.276-1.872z',
    audio: 'M11.584 10.544v4.291a3 3 0 0 0-.832-.124c-1.401 0-2.498.916-2.498 2.086 0 1.168 1.097 2.081 2.498 2.081 1.4 0 2.497-.913 2.497-2.081v-4.312l1.091 1.039a.83.83 0 0 0 1.177-.03.834.834 0 0 0-.03-1.18L12.99 9.94a.833.833 0 0 0-1.406.604',
    archive: 'M11.2 9.5h1.6v1.6h-1.6zm0 3.2h1.6v1.6h-1.6zm0 3.2h1.6v2.6h-1.6zM12.8 11.1h1.6v1.6h-1.6zm0 3.2h1.6v1.6h-1.6z',
  };
  let s = '<svg xmlns="http://www.w3.org/2000/svg" style="position:absolute;width:0;height:0;overflow:hidden" aria-hidden="true"><defs>' +
    '</defs>';
  for (const k in P) s += `<symbol id="i-${k}" viewBox="0 0 24 24"><path fill-rule="evenodd" clip-rule="evenodd" d="${P[k]}"/></symbol>`;
  for (const k in F) s += `<symbol id="i-file-${k}" viewBox="0 0 24 24"><path fill-rule="evenodd" d="${P.file}"/><path fill-rule="evenodd" d="${F[k]}"/></symbol>`;
  s += '<symbol id="i-globe" viewBox="0 0 24 24"><g fill="none" stroke="currentColor" stroke-width="1.6"><circle cx="12" cy="12" r="9.2"/><path d="M2.8 12h18.4M12 2.8c2.6 2.5 3.8 5.6 3.8 9.2s-1.2 6.7-3.8 9.2c-2.6-2.5-3.8-5.6-3.8-9.2S9.4 5.3 12 2.8"/></g></symbol>';
  s += '<symbol id="i-logo" viewBox="132.5 161.8 779 779"><defs><linearGradient id="kl-g1" x1="615.9" y1="754.5" x2="384" y2="906" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#3A2CC0"/><stop offset="1" stop-color="#6F95FF"/></linearGradient><linearGradient id="kl-g2" x1="475.1" y1="189.8" x2="418.2" y2="403.9" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#8FDCFF"/><stop offset="1" stop-color="#55B9FF"/></linearGradient><linearGradient id="kl-g3" x1="475.1" y1="189.8" x2="729.6" y2="326.2" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#7A78FA"/><stop offset="1" stop-color="#5B54EC"/></linearGradient><linearGradient id="kl-g4" x1="522" y1="378" x2="615.9" y2="754.5" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#45A2FF"/><stop offset="1" stop-color="#2569EE"/></linearGradient><linearGradient id="kl-g5" x1="584.3" y1="362.5" x2="615.9" y2="754.5" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#4A3BDB"/><stop offset="1" stop-color="#2F1FA6"/></linearGradient><linearGradient id="kl-g6" x1="476.5" y1="195.6" x2="613.4" y2="744.8" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#FFFFFF" stop-opacity="0.55"/><stop offset="0.5" stop-color="#FFFFFF" stop-opacity="0.28"/><stop offset="1" stop-color="#FFFFFF" stop-opacity="0.00"/></linearGradient></defs><g><path fill="url(#kl-g1)" d="M609.5 742.6C608.9 744.9 607.2 752.2 606.1 756.8C604.9 761.4 603.7 765.9 602.4 770.2C601.2 774.5 599.9 778.7 598.6 782.7C597.4 786.7 596.1 790.6 594.8 794.3C593.5 798 592.2 801.6 590.8 805.1C589.5 808.5 588.2 811.9 586.9 815.1C585.5 818.3 584.2 821.3 582.9 824.4C581.5 827.4 580.4 830.3 579 833.2C577.6 836 576.2 838.7 574.6 841.4C573 844 571.3 846.5 569.5 849C567.7 851.4 565.8 853.8 563.7 856.1C561.7 858.3 559.5 860.5 557.1 862.6C554.7 864.7 552.2 866.7 549.5 868.7C546.8 870.6 544 872.5 540.9 874.3C537.8 876.1 534.6 877.8 531.1 879.4C527.7 881 524.1 882.6 520.2 884C516.4 885.5 512.3 886.8 508 888.1C503.8 889.3 499.3 890.5 494.5 891.6C489.8 892.7 484.9 893.6 479.7 894.5C474.6 895.4 469.2 896.2 463.5 896.9C457.9 897.6 452 898.2 445.9 898.7C439.8 899.2 433.5 899.6 426.8 899.9C420.2 900.2 413.4 900.4 406.3 900.5C399.2 900.6 387.9 900.5 384.2 900.5C381.1 900.4 378.6 902.8 378.5 905.8C378.4 908.9 380.8 911.4 383.8 911.5C387.5 911.7 399 912.2 406.2 912.4C413.4 912.6 420.4 912.8 427.1 912.8C433.9 912.8 440.4 912.7 446.7 912.5C453 912.3 459 912 464.9 911.6C470.8 911.2 476.4 910.8 481.9 910.1C487.4 909.5 492.6 908.8 497.7 908C502.8 907.2 507.7 906.2 512.4 905.2C517.2 904.1 521.7 903 526.1 901.7C530.5 900.4 534.7 899 538.7 897.5C542.8 895.9 546.7 894.3 550.4 892.5C554.2 890.7 557.8 888.7 561.2 886.7C564.7 884.6 568 882.4 571.1 880.1C574.3 877.8 577.3 875.3 580.2 872.7C583 870.1 585.8 867.3 588.3 864.4C590.9 861.6 593.3 858.6 595.6 855.4C597.9 852.3 600 849.1 602 845.7C604 842.3 606 838.8 607.6 835.2C609.2 831.5 610.5 827.7 611.7 823.8C612.9 819.9 613.8 815.9 614.7 811.8C615.5 807.6 616.1 803.4 616.6 799.1C617 794.8 617.3 790.4 617.5 785.9C617.7 781.4 617.8 776.9 617.7 772.2C617.7 767.5 617.5 762.8 617.3 757.9C617.1 753.1 616.6 745.6 616.5 743.1Z"/></g><g><path fill="url(#kl-g2)" d="M314.4 429.8L475.1 189.8L522 378Z"/><path fill="url(#kl-g3)" d="M475.1 189.8L729.6 326.2L522 378Z"/><path fill="url(#kl-g4)" d="M314.4 429.8L522 378L615.9 754.5Z"/><path fill="url(#kl-g5)" d="M522 378L729.6 326.2L615.9 754.5Z"/></g><g><path fill="url(#kl-g6)" d="M478.9 195L474.1 196.2L612.7 745L614.2 744.6Z"/></g></symbol>';
  s += '</svg>';
  const t = document.createElement('template');
  t.innerHTML = s;
  document.documentElement.appendChild(t.content);
})();

const $ = (sel, root = document) => root.querySelector(sel);

/** A stored address used as a link (a saved login's site, a history entry, a download's
 *  source): never a javascript: (or vbscript:) URL. WebKit runs those on any click the
 *  page's own handler doesn't stop (a middle click, a drag), in this privileged page,
 *  before any navigation policy sees them; the URL parser also catches "java\tscript:". */
function safeUrl(v) {
  try { return /^(javascript|vbscript):$/.test(new URL(String(v), location.href).protocol) ? '#' : v; } catch { return '#'; }
}

/** Element builder: h('div.cls', {attr}, ...children). */
function h(tag, attrs, ...children) {
  const [name, ...classes] = tag.split('.');
  const el = document.createElement(name || 'div');
  if (classes.length) el.className = classes.join(' ');
  if (attrs) for (const k in attrs) {
    const v = attrs[k];
    if (v == null || v === false) continue;
    if (k.startsWith('on')) el.addEventListener(k.slice(2), v);
    else if (k === 'text') el.textContent = v;
    else if (k === 'href' || k === 'src' || k === 'action' || k === 'formaction') el.setAttribute(k, safeUrl(v));
    else el.setAttribute(k, v === true ? '' : v);
  }
  for (const c of children) if (c != null && c !== false) el.append(c);
  return el;
}

function icon(name, cls) {
  const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
  svg.setAttribute('class', 'i' + (cls ? ' ' + cls : ''));
  svg.setAttribute('aria-hidden', 'true');
  const use = document.createElementNS('http://www.w3.org/2000/svg', 'use');
  use.setAttribute('href', '#i-' + name);
  svg.append(use);
  return svg;
}

/** Local favicon cache only. Opening a list must never visit the sites in it. */
const deadFavicons = new Set();
function favicon(url) {
  let host = '';
  try { const u = new URL(url); if (/^https?:$/.test(u.protocol)) host = u.hostname; } catch {}
  if (!host || deadFavicons.has(host)) return icon('globe', 'fav globe');
  const img = h('img.fav', { src: `/cached-icon?host=${encodeURIComponent(host)}`, alt: '', loading: 'lazy', decoding: 'async' });
  img.onerror = () => { deadFavicons.add(host); img.replaceWith(icon('globe', 'fav globe')); };
  return img;
}

function hostOf(url) { try { return new URL(url).host || url; } catch { return url; } }

// ---------- Dates ----------
function dayKey(ms) { const d = new Date(ms); return d.getFullYear() * 10000 + d.getMonth() * 100 + d.getDate(); }
function fullDate(ms) {
  return new Date(ms).toLocaleDateString(undefined, { weekday: 'long', year: 'numeric', month: 'long', day: 'numeric' });
}
function relativeDay(ms) {
  const today = dayKey(Date.now()), yesterday = dayKey(Date.now() - 864e5), k = dayKey(ms);
  return k === today ? 'Today' : k === yesterday ? 'Yesterday' : '';
}
function timeOf(ms) { return new Date(ms).toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' }).replace(/ (?=[AP]M)/, '\u202f'); }

// ---------- Action menu ----------
let openMenu = null;
function closeMenu() {
  if (!openMenu) return;
  openMenu.el.remove();
  openMenu.anchor && openMenu.anchor.focus({ preventScroll: true });
  openMenu = null;
}
/** items: [{label, action, disabled}] or '-' for a separator. */
function showMenu(anchor, items, at) {
  closeMenu();
  const el = h('div.menu', { role: 'menu', tabindex: '-1' });
  for (const it of items) {
    if (it === '-') { el.append(h('hr')); continue; }
    el.append(h('button', { role: 'menuitem', disabled: it.disabled, text: it.label,
      onclick: () => { closeMenu(); it.action(); } }));
  }
  document.body.append(el);
  const r = at ? { left: at.x, right: at.x, top: at.y, bottom: at.y } : anchor.getBoundingClientRect();
  const w = el.offsetWidth, hgt = el.offsetHeight;
  let x = at ? r.left : r.right - w, y = r.bottom + 4;
  if (y + hgt > innerHeight - 8) y = Math.max(8, r.top - hgt - 4);
  x = Math.max(8, Math.min(x, innerWidth - w - 8));
  el.style.left = x + 'px';
  el.style.top = y + 'px';
  openMenu = { el, anchor: at ? null : anchor };
  const first = el.querySelector('button:not(:disabled)');
  (first || el).focus({ preventScroll: true });
  el.addEventListener('keydown', e => {
    const btns = [...el.querySelectorAll('button:not(:disabled)')];
    const i = btns.indexOf(document.activeElement);
    if (e.key === 'Escape' || e.key === 'Tab') { closeMenu(); e.preventDefault(); return; }
    if (!btns.length) return;
    const steps = { Home: 0, End: btns.length - 1, ArrowDown: (i + 1) % btns.length, ArrowUp: (i - 1 + btns.length) % btns.length };
    if (Object.hasOwn(steps, e.key)) { e.preventDefault(); btns[steps[e.key]].focus(); }
  });
}
addEventListener('mousedown', e => { if (openMenu && !openMenu.el.contains(e.target)) closeMenu(); }, true);
addEventListener('blur', closeMenu);
addEventListener('resize', closeMenu);
document.addEventListener('scroll', e => {
  if (openMenu && !openMenu.el.contains(e.target)) closeMenu();
}, true);

// ---------- Dialogs ----------
/** Opens a modal dialog; resolves to true when the action button is used. */
function showDialog({ title, body, ok = 'OK', cancel = 'Cancel', danger = false, onOpen }) {
  return new Promise(resolve => {
    const okBtn = h('button.btn.primary', { type: 'submit', value: 'ok', text: ok });
    const form = h('form', { method: 'dialog' },
      h('h2', { text: title }),
      h('div.content', null, ...(Array.isArray(body) ? body : [body])),
      h('div.buttons', null, h('button.btn', { type: 'button', text: cancel, onclick: () => dlg.close('cancel') }), okBtn));
    const dlg = h('dialog', null, form);
    // Cancel is a plain button, so Enter in a field submits through the action button (the only
    // submit button). A submit without a submitter is treated the same way.
    form.addEventListener('submit', e => { if (!e.submitter) { e.preventDefault(); if (!okBtn.disabled && form.reportValidity()) dlg.close('ok'); } });
    document.body.append(dlg);
    dlg.addEventListener('close', () => { resolve(dlg.returnValue === 'ok'); dlg.remove(); });
    dlg.showModal();
    onOpen && onOpen(dlg, okBtn);
  });
}

// ---------- Toast ----------
let toastTimer;
function toast(message, action) {
  $('.toast') && $('.toast').remove();
  const el = h('div.toast', { role: 'status' }, h('span', { text: message }));
  if (action) el.append(h('button', { text: action.label, onclick: () => { el.remove(); action.run(); } }));
  el.append(h('button.icon-btn', { 'aria-label': 'Close', style: 'color:inherit', onclick: () => el.remove() }, icon('close')));
  document.body.append(el);
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { el.classList.add('out'); setTimeout(() => el.remove(), 130); }, 5000);
}

function copyText(text) {
  if (navigator.clipboard && window.isSecureContext) return navigator.clipboard.writeText(text).catch(() => fallbackCopy(text));
  fallbackCopy(text);
  return Promise.resolve();
}
function fallbackCopy(text) {
  const ta = h('textarea', { style: 'position:fixed;opacity:0' });
  ta.value = text;
  document.body.append(ta);
  ta.select();
  document.execCommand('copy');
  ta.remove();
}

/** Toolbar search field: debounced callback, ⌘F / "/" focus, Escape clears. */
function bindSearch(input, onChange, delay = 100, shortcuts = true) {
  const box = input.closest('.search');
  const clear = h('button.icon-btn.clear', { type: 'button', 'aria-label': 'Clear search', hidden: true }, icon('close'));
  box.append(clear);
  let pending;
  function set(value) {
    clearTimeout(pending);
    input.value = value;
    clear.hidden = !value;
  }
  input.addEventListener('input', () => {
    clearTimeout(pending);
    clear.hidden = !input.value;
    if (delay && input.value) pending = setTimeout(() => onChange(input.value.trim()), delay);
    else onChange(input.value.trim());
  });
  input.addEventListener('keydown', e => { if (e.key === 'Escape' && !e.isComposing && input.value) { e.preventDefault(); set(''); onChange(''); } });
  clear.addEventListener('click', () => { set(''); onChange(''); input.focus(); });
  if (shortcuts) addEventListener('keydown', e => {
    if (e.defaultPrevented || e.isComposing || document.querySelector('dialog[open]')) return;
    if ((e.metaKey && e.key === 'f') || (e.key === '/' && !/INPUT|TEXTAREA|SELECT/.test(document.activeElement.tagName))) {
      input.focus(); input.select(); e.preventDefault();
    }
  });
  return { set };
}

/** Brave's "Delete browsing data" dialog (shared by history + settings). */
function clearBrowsingData() {
  const opt = (key, title, desc, checked = true) => h('label.option', null,
    h('input.check', { type: 'checkbox', name: key, checked }),
    h('span', null, h('b', { text: title }), h('small', { text: desc })));
  const range = h('select.input', { 'aria-label': 'Time range', style: 'height:36px;width:100%' },
    ...[['1', 'Last hour'], ['24', 'Last 24 hours'], ['168', 'Last 7 days'], ['672', 'Last 4 weeks'], ['0', 'All time']]
      .map(([value, text]) => h('option', { value, text })));
  range.value = '0';
  const body = [
    h('label.field', null, h('span', { text: 'Time range' }), range),
    opt('history', 'Browsing history', 'Clears history and autocompletions in the address bar.'),
    opt('downloads', 'Download history', 'Clears the list of downloads. The files stay on your Mac.', false),
    opt('cookies', 'Cookies and other site data', 'Signs you out of most sites.'),
    opt('cache', 'Cached images and files', 'Frees up space. Some sites may load more slowly on your next visit.'),
    opt('siteSettings', 'Site settings', 'Camera, microphone and location permissions you gave sites. Always all of them, whatever the time range.', false),
  ];
  return showDialog({ title: 'Delete browsing data', body, ok: 'Delete data', onOpen(dlg, okBtn) {
    const boxes = [...dlg.querySelectorAll('.check')];
    const sync = () => { okBtn.disabled = !boxes.some(b => b.checked); };
    boxes.forEach(b => b.addEventListener('change', sync));
    dlg.addEventListener('close', () => {
      if (dlg.returnValue !== 'ok') return;
      const args = { hours: parseInt(range.value, 10) || 0 };
      boxes.forEach(b => { args[b.name] = b.checked; });
      kite.call('browsingData.clear', args).then(() => {
        toast('Browsing data deleted');
        document.dispatchEvent(new CustomEvent('kite:cleared', { detail: args }));
      }).catch(() => toast('Some browsing data could not be deleted. Try again.'));
    });
  } });
}

/** Opens a URL in this tab, or a new tab for ⌘/middle click. */
function openUrl(url, e) {
  const newTab = !!(e && (e.metaKey || e.ctrlKey || e.button === 1));
  // The fallback only ever follows web links: a javascript: (or data:) URL would run
  // in this privileged page. The bridge refuses those schemes too.
  kite.call('open', { url, newTab }).catch(() => { if (/^https?:\/\//i.test(String(url))) location.href = url; });
}
