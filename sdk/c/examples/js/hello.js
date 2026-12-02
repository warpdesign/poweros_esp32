// SPDX-License-Identifier: MIT
// Ladybird's js on PowerOS: C:js C:test/hello.js, with this file put there by
// -Dextra=a64psci:c/test/hello.js=sdk/c/examples/js/hello.js.
const fib = n => n < 2 ? n : fib(n - 1) + fib(n - 2);
console.log("fib(25) =", fib(25));
const m = new Map([[1, "one"], [2, "two"]]);
console.log([...m.values()].join(", "), JSON.stringify({ a: [1, 2, { b: null }] }));
console.log("regex:", "PowerOS on AArch64".replace(/(\w+)OS/, "$1-os"), /\p{Lu}/u.test("É"));
console.log(new Intl.NumberFormat("de-DE").format(1234567.891), new Date(0).toISOString());
class A { #x = 42; get x() { return this.#x; } }
let garbage = []; for (let i = 0; i < 200000; i++) garbage.push({ i, s: "s" + i }); garbage = null;
console.log("class:", new A().x, "BigInt:", (2n ** 100n).toString());
Promise.resolve(7).then(v => console.log("promise:", v));
