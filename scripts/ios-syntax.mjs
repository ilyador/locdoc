// Regenerate with node --import tsx scripts/ios-syntax.mjs > ios/Resources/SyntaxReference.json
import { syntaxReference } from "../src/syntax-reference.ts";

console.log(JSON.stringify(syntaxReference, null, 2));
